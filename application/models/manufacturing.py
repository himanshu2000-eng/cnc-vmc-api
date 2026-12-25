"""Configurable Manufacturing Jobs & Multi-Operation Routing models and REST APIs.

Strictly additive extension of Nexora ERP's CNC/VMC shop-floor module:
- Preserves all existing `cnc_job`, `cnc_machine`, `cnc_work_session` rows & APIs.
- Enforces granular RBAC via `services.rbac_service.require_permission`.
- Enforces tenant (`industry_id`), branch (`allowed_branch_ids`), and assignment scope.
- Never treats customer-owned material as company-owned stock valuation.
- Supports idempotent operator session submissions for Flutter retry safety.
"""

from __future__ import annotations

import json
import logging
from datetime import UTC, date, datetime
from typing import Any, Literal

from fastapi import APIRouter, Depends, HTTPException, Query
from pydantic import BaseModel, Field
from sqlalchemy import (
    Boolean,
    Column,
    Date,
    DateTime,
    Float,
    ForeignKey,
    Integer,
    String,
    Text,
    UniqueConstraint,
    text,
)

from application import Base
from services.db_service import DatabaseHandler
from services.manufacturing_service import (
    LIFECYCLE_TO_LEGACY_STATUS,
    compute_customer_material_balance,
    compute_max_producible_assemblies,
    compute_operation_readiness,
    validate_dag,
    validate_lifecycle_transition,
    validate_quantity_disposition,
)
from services.rbac_service import (
    CncAuthContext,
    check_branch_access,
    require_permission,
)

logger = logging.getLogger("uvicorn.error")

router = APIRouter(prefix="/manufacturing", tags=["Configurable Manufacturing & Routing"])

OwnershipType = Literal["customer_owned", "company_owned", "mixed"]
TransferMode = Literal["partial", "batch"]
MovementType = Literal[
    "customer_inward",
    "company_issue",
    "consume",
    "transfer",
    "process",
    "inspect_accept",
    "inspect_reject",
    "inspect_rework",
    "scrap",
    "loss",
    "customer_return",
    "finished_goods_receipt",
    "dispatch",
]


# ---------------------------------------------------------------------------
# SQLAlchemy Models (strictly additive)
# ---------------------------------------------------------------------------


class MfgJobType(Base):
    __tablename__ = "mfg_job_type"
    __table_args__ = (
        UniqueConstraint("industry_id", "code", name="uq_mfg_job_type_ind_code"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True, index=True)
    code = Column(String(48), nullable=False)
    name = Column(String(120), nullable=False)
    description = Column(Text, nullable=True)
    is_active = Column(Boolean, nullable=False, default=True, server_default=text("true"))
    is_system = Column(Boolean, nullable=False, default=False, server_default=text("false"))
    material_ownership_policy = Column(String(32), nullable=False, default="company_owned")
    requires_customer_inward = Column(Boolean, nullable=False, default=False, server_default=text("false"))
    requires_bom = Column(Boolean, nullable=False, default=False, server_default=text("false"))
    requires_routing = Column(Boolean, nullable=False, default=True, server_default=text("true"))
    requires_quality_inspection = Column(Boolean, nullable=False, default=True, server_default=text("true"))
    assembly_enabled = Column(Boolean, nullable=False, default=False, server_default=text("false"))
    partial_transfer_enabled = Column(Boolean, nullable=False, default=True, server_default=text("true"))
    finished_goods_enabled = Column(Boolean, nullable=False, default=False, server_default=text("false"))
    delivery_mode = Column(String(40), nullable=False, default="finished_goods_dispatch")
    billing_mode = Column(String(40), nullable=False, default="product_sale")
    default_routing_template_id = Column(Integer, nullable=True)
    version = Column(Integer, nullable=False, default=1, server_default=text("1"))
    created_by = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))
    updated_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class MfgRoutingTemplate(Base):
    __tablename__ = "mfg_routing_template"
    __table_args__ = (
        UniqueConstraint("industry_id", "code", name="uq_mfg_routing_ind_code"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    code = Column(String(48), nullable=False)
    name = Column(String(160), nullable=False)
    description = Column(Text, nullable=True)
    current_version = Column(Integer, nullable=False, default=1, server_default=text("1"))
    is_active = Column(Boolean, nullable=False, default=True, server_default=text("true"))
    created_by = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))
    updated_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class MfgRoutingTemplateVersion(Base):
    __tablename__ = "mfg_routing_template_version"
    __table_args__ = (
        UniqueConstraint("template_id", "version", name="uq_mfg_routing_tpl_version"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    template_id = Column(Integer, ForeignKey("mfg_routing_template.id", ondelete="CASCADE"), nullable=False, index=True)
    version = Column(Integer, nullable=False, default=1)
    notes = Column(Text, nullable=True)
    is_published = Column(Boolean, nullable=False, default=True, server_default=text("true"))
    created_by = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class MfgRoutingOperation(Base):
    __tablename__ = "mfg_routing_operation"
    __table_args__ = (
        UniqueConstraint("version_id", "operation_code", name="uq_mfg_routing_op_code"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    version_id = Column(Integer, ForeignKey("mfg_routing_template_version.id", ondelete="CASCADE"), nullable=False, index=True)
    operation_code = Column(String(40), nullable=False)
    operation_name = Column(String(140), nullable=False)
    sequence_order = Column(Integer, nullable=False, default=10)
    work_center = Column(String(80), nullable=True)
    default_machine_id = Column(Integer, ForeignKey("cnc_machine.id"), nullable=True)
    planned_setup_minutes = Column(Float, nullable=False, default=0, server_default=text("0"))
    planned_cycle_minutes = Column(Float, nullable=False, default=0, server_default=text("0"))
    transfer_mode = Column(String(16), nullable=False, default="partial", server_default=text("'partial'"))
    is_assembly = Column(Boolean, nullable=False, default=False, server_default=text("false"))
    requires_inspection = Column(Boolean, nullable=False, default=False, server_default=text("false"))
    qty_multiplier = Column(Float, nullable=False, default=1.0, server_default=text("1"))
    instructions = Column(Text, nullable=True)
    drawing_reference = Column(String(120), nullable=True)


class MfgRoutingDependency(Base):
    __tablename__ = "mfg_routing_dependency"
    __table_args__ = (
        UniqueConstraint("version_id", "predecessor_code", "successor_code", name="uq_mfg_routing_dep"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    version_id = Column(Integer, ForeignKey("mfg_routing_template_version.id", ondelete="CASCADE"), nullable=False, index=True)
    predecessor_code = Column(String(40), nullable=False)
    successor_code = Column(String(40), nullable=False)
    required_ratio = Column(Float, nullable=False, default=1.0, server_default=text("1"))


class MfgBomHeader(Base):
    __tablename__ = "mfg_bom_header"
    __table_args__ = (
        UniqueConstraint("industry_id", "code", "version", name="uq_mfg_bom_ind_code_ver"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    code = Column(String(48), nullable=False)
    name = Column(String(160), nullable=False)
    product_id = Column(Integer, ForeignKey("product_product.id"), nullable=True, index=True)
    version = Column(Integer, nullable=False, default=1, server_default=text("1"))
    revision_notes = Column(Text, nullable=True)
    is_active = Column(Boolean, nullable=False, default=True, server_default=text("true"))
    created_by = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))
    updated_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class MfgBomLine(Base):
    __tablename__ = "mfg_bom_line"

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    bom_id = Column(Integer, ForeignKey("mfg_bom_header.id", ondelete="CASCADE"), nullable=False, index=True)
    component_product_id = Column(Integer, ForeignKey("product_product.id"), nullable=True)
    component_code = Column(String(60), nullable=True)
    component_name = Column(String(160), nullable=False)
    qty_per_unit = Column(Float, nullable=False)
    uom = Column(String(24), nullable=False, default="pcs", server_default=text("'pcs'"))
    ownership_rule = Column(String(32), nullable=False, default="company_owned", server_default=text("'company_owned'"))
    scrap_allowance_pct = Column(Float, nullable=False, default=0, server_default=text("0"))
    notes = Column(Text, nullable=True)


class MfgJobOperation(Base):
    __tablename__ = "mfg_job_operation"
    __table_args__ = (
        UniqueConstraint("job_id", "operation_code", name="uq_mfg_job_op_code"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=True, index=True)
    job_id = Column(Integer, ForeignKey("cnc_job.id", ondelete="CASCADE"), nullable=False, index=True)
    operation_code = Column(String(40), nullable=False)
    operation_name = Column(String(140), nullable=False)
    sequence_order = Column(Integer, nullable=False, default=10)
    work_center = Column(String(80), nullable=True)
    machine_id = Column(Integer, ForeignKey("cnc_machine.id"), nullable=True, index=True)
    planned_setup_minutes = Column(Float, nullable=False, default=0, server_default=text("0"))
    planned_cycle_minutes = Column(Float, nullable=False, default=0, server_default=text("0"))
    transfer_mode = Column(String(16), nullable=False, default="partial", server_default=text("'partial'"))
    is_assembly = Column(Boolean, nullable=False, default=False, server_default=text("false"))
    requires_inspection = Column(Boolean, nullable=False, default=False, server_default=text("false"))
    planned_qty = Column(Float, nullable=False, default=0)
    received_qty = Column(Float, nullable=False, default=0, server_default=text("0"))
    processed_qty = Column(Float, nullable=False, default=0, server_default=text("0"))
    accepted_qty = Column(Float, nullable=False, default=0, server_default=text("0"))
    rejected_qty = Column(Float, nullable=False, default=0, server_default=text("0"))
    rework_qty = Column(Float, nullable=False, default=0, server_default=text("0"))
    scrap_qty = Column(Float, nullable=False, default=0, server_default=text("0"))
    transferred_qty = Column(Float, nullable=False, default=0, server_default=text("0"))
    status = Column(String(24), nullable=False, default="pending", server_default=text("'pending'"))
    instructions = Column(Text, nullable=True)
    drawing_reference = Column(String(120), nullable=True)
    started_at = Column(DateTime(timezone=True), nullable=True)
    ended_at = Column(DateTime(timezone=True), nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))
    updated_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class MfgJobOperationDependency(Base):
    __tablename__ = "mfg_job_operation_dependency"
    __table_args__ = (
        UniqueConstraint("job_id", "predecessor_op_id", "successor_op_id", name="uq_mfg_job_op_dep"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    job_id = Column(Integer, ForeignKey("cnc_job.id", ondelete="CASCADE"), nullable=False, index=True)
    predecessor_op_id = Column(Integer, ForeignKey("mfg_job_operation.id", ondelete="CASCADE"), nullable=False, index=True)
    successor_op_id = Column(Integer, ForeignKey("mfg_job_operation.id", ondelete="CASCADE"), nullable=False, index=True)
    required_ratio = Column(Float, nullable=False, default=1.0, server_default=text("1"))
    transferred_qty = Column(Float, nullable=False, default=0, server_default=text("0"))


class MfgJobOperationAssignment(Base):
    __tablename__ = "mfg_job_operation_assignment"
    __table_args__ = (
        UniqueConstraint("operation_id", "user_id", name="uq_mfg_job_op_user"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    operation_id = Column(Integer, ForeignKey("mfg_job_operation.id", ondelete="CASCADE"), nullable=False, index=True)
    user_id = Column(Integer, ForeignKey("mobile_users.id", ondelete="CASCADE"), nullable=False, index=True)
    assigned_by = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class MfgOperationEvent(Base):
    __tablename__ = "mfg_operation_event"
    __table_args__ = (
        UniqueConstraint("industry_id", "idempotency_key", name="uq_mfg_op_event_idem"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    job_id = Column(Integer, ForeignKey("cnc_job.id", ondelete="CASCADE"), nullable=False, index=True)
    operation_id = Column(Integer, ForeignKey("mfg_job_operation.id", ondelete="CASCADE"), nullable=True, index=True)
    event_type = Column(String(40), nullable=False)
    quantity = Column(Float, nullable=False, default=0)
    actor_user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    idempotency_key = Column(String(120), nullable=True)
    notes = Column(Text, nullable=True)
    payload_json = Column(Text, nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class MfgMaterialLot(Base):
    __tablename__ = "mfg_material_lot"
    __table_args__ = (
        UniqueConstraint("industry_id", "lot_number", name="uq_mfg_material_lot_num"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=True, index=True)
    job_id = Column(Integer, ForeignKey("cnc_job.id"), nullable=True, index=True)
    customer_id = Column(Integer, ForeignKey("res_partner.id"), nullable=True)
    product_id = Column(Integer, ForeignKey("product_product.id"), nullable=True)
    lot_number = Column(String(64), nullable=False)
    material_name = Column(String(160), nullable=False)
    ownership = Column(String(32), nullable=False, default="company_owned")
    uom = Column(String(24), nullable=False, default="pcs", server_default=text("'pcs'"))
    received_qty = Column(Float, nullable=False, default=0)
    available_qty = Column(Float, nullable=False, default=0)
    reference_doc = Column(String(80), nullable=True)
    notes = Column(Text, nullable=True)
    created_by = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class MfgMaterialMovement(Base):
    __tablename__ = "mfg_material_movement"

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=True)
    job_id = Column(Integer, ForeignKey("cnc_job.id"), nullable=False, index=True)
    operation_id = Column(Integer, ForeignKey("mfg_job_operation.id"), nullable=True)
    lot_id = Column(Integer, ForeignKey("mfg_material_lot.id"), nullable=True, index=True)
    product_id = Column(Integer, ForeignKey("product_product.id"), nullable=True)
    material_name = Column(String(160), nullable=False)
    ownership = Column(String(32), nullable=False, default="company_owned")
    movement_type = Column(String(40), nullable=False)
    quantity = Column(Float, nullable=False)
    uom = Column(String(24), nullable=False, default="pcs", server_default=text("'pcs'"))
    reference_doc = Column(String(80), nullable=True)
    notes = Column(Text, nullable=True)
    actor_user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class MfgQualityInspection(Base):
    __tablename__ = "mfg_quality_inspection"

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    job_id = Column(Integer, ForeignKey("cnc_job.id", ondelete="CASCADE"), nullable=False, index=True)
    operation_id = Column(Integer, ForeignKey("mfg_job_operation.id", ondelete="CASCADE"), nullable=True, index=True)
    inspected_qty = Column(Float, nullable=False)
    accepted_qty = Column(Float, nullable=False, default=0)
    rejected_qty = Column(Float, nullable=False, default=0)
    rework_qty = Column(Float, nullable=False, default=0)
    scrap_qty = Column(Float, nullable=False, default=0)
    defect_reason = Column(String(160), nullable=True)
    is_reinspection = Column(Boolean, nullable=False, default=False, server_default=text("false"))
    inspector_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    notes = Column(Text, nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class MfgAssemblyConsumption(Base):
    __tablename__ = "mfg_assembly_consumption"

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    job_id = Column(Integer, ForeignKey("cnc_job.id", ondelete="CASCADE"), nullable=False, index=True)
    operation_id = Column(Integer, ForeignKey("mfg_job_operation.id"), nullable=True)
    output_qty = Column(Float, nullable=False)
    reject_qty = Column(Float, nullable=False, default=0)
    components_json = Column(Text, nullable=False)
    actor_user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    notes = Column(Text, nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class MfgJobDelivery(Base):
    __tablename__ = "mfg_job_delivery"

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=True)
    job_id = Column(Integer, ForeignKey("cnc_job.id", ondelete="CASCADE"), nullable=False, index=True)
    customer_id = Column(Integer, ForeignKey("res_partner.id"), nullable=True)
    challan_number = Column(String(64), nullable=False)
    delivery_type = Column(String(40), nullable=False, default="customer_return_challan")
    quantity = Column(Float, nullable=False)
    uom = Column(String(24), nullable=False, default="pcs", server_default=text("'pcs'"))
    billing_basis = Column(String(40), nullable=False, default="service_charge")
    service_amount = Column(Float, nullable=True)
    delivery_date = Column(Date, nullable=False, default=date.today)
    notes = Column(Text, nullable=True)
    created_by = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


# ---------------------------------------------------------------------------
# Request Schemas
# ---------------------------------------------------------------------------


class JobTypePayload(BaseModel):
    code: str = Field(min_length=2, max_length=48)
    name: str = Field(min_length=2, max_length=120)
    description: str | None = None
    is_active: bool = True
    material_ownership_policy: OwnershipType = "company_owned"
    requires_customer_inward: bool = False
    requires_bom: bool = False
    requires_routing: bool = True
    requires_quality_inspection: bool = True
    assembly_enabled: bool = False
    partial_transfer_enabled: bool = True
    finished_goods_enabled: bool = False
    delivery_mode: str = "finished_goods_dispatch"
    billing_mode: str = "product_sale"
    default_routing_template_id: int | None = None


class RoutingOperationInput(BaseModel):
    operation_code: str = Field(min_length=1, max_length=40)
    operation_name: str = Field(min_length=1, max_length=140)
    sequence_order: int = 10
    work_center: str | None = None
    default_machine_id: int | None = None
    planned_setup_minutes: float = Field(default=0, ge=0)
    planned_cycle_minutes: float = Field(default=0, ge=0)
    transfer_mode: TransferMode = "partial"
    is_assembly: bool = False
    requires_inspection: bool = False
    qty_multiplier: float = Field(default=1.0, gt=0)
    instructions: str | None = None
    drawing_reference: str | None = None


class RoutingDependencyInput(BaseModel):
    predecessor_code: str
    successor_code: str
    required_ratio: float = Field(default=1.0, gt=0)


class ValidateDagRequest(BaseModel):
    operation_codes: list[str]
    dependencies: list[RoutingDependencyInput] = Field(default_factory=list)


class RoutingTemplateCreateRequest(BaseModel):
    code: str = Field(min_length=2, max_length=48)
    name: str = Field(min_length=2, max_length=160)
    description: str | None = None
    notes: str | None = None
    operations: list[RoutingOperationInput] = Field(min_length=1)
    dependencies: list[RoutingDependencyInput] = Field(default_factory=list)


class RoutingVersionCreateRequest(BaseModel):
    notes: str | None = None
    operations: list[RoutingOperationInput] = Field(min_length=1)
    dependencies: list[RoutingDependencyInput] = Field(default_factory=list)


class BomLineInput(BaseModel):
    component_product_id: int | None = None
    component_code: str | None = None
    component_name: str = Field(min_length=1, max_length=160)
    qty_per_unit: float = Field(gt=0)
    uom: str = "pcs"
    ownership_rule: OwnershipType = "company_owned"
    scrap_allowance_pct: float = Field(default=0, ge=0, le=100)
    notes: str | None = None


class BomCreateRequest(BaseModel):
    code: str = Field(min_length=2, max_length=48)
    name: str = Field(min_length=2, max_length=160)
    product_id: int | None = None
    version: int = Field(default=1, ge=1)
    revision_notes: str | None = None
    lines: list[BomLineInput] = Field(min_length=1)


class CreateMfgJobRequest(BaseModel):
    title: str = Field(min_length=2, max_length=160)
    job_code: str | None = Field(default=None, max_length=40)
    part_number: str | None = Field(default=None, max_length=80)
    description: str | None = None
    branch_id: int | None = None
    job_type_id: int
    customer_id: int | None = None
    product_id: int | None = None
    bom_id: int | None = None
    routing_template_id: int | None = None
    routing_version: int | None = None
    drawing_number: str | None = None
    drawing_revision: str | None = None
    target_pieces: int = Field(gt=0, le=10_000_000)
    expected_hours: float = Field(default=8.0, gt=0, le=100_000)
    priority: Literal["low", "medium", "high", "urgent"] = "medium"
    due_date: date | None = None
    planned_start: datetime | None = None
    planned_end: datetime | None = None
    default_machine_id: int | None = None
    assigned_user_ids: list[int] = Field(default_factory=list)


class JobTransitionRequest(BaseModel):
    lifecycle_status: Literal["draft", "confirmed", "released", "in_progress", "on_hold", "completed", "cancelled"]
    notes: str | None = None


class AssignOperationRequest(BaseModel):
    machine_id: int | None = None
    user_ids: list[int] = Field(default_factory=list)


class StartOperationRequest(BaseModel):
    machine_id: int | None = None
    source: Literal["mobile", "web"] = "mobile"
    notes: str | None = None
    idempotency_key: str | None = Field(default=None, max_length=120)


class StopOperationRequest(BaseModel):
    processed_qty: float = Field(default=0, ge=0)
    accepted_qty: float | None = Field(default=None, ge=0)
    rejected_qty: float = Field(default=0, ge=0)
    rework_qty: float = Field(default=0, ge=0)
    scrap_qty: float = Field(default=0, ge=0)
    stop_reason: str = Field(default="Shift End", max_length=120)
    notes: str | None = None
    mark_completed: bool = False
    idempotency_key: str | None = Field(default=None, max_length=120)


class TransferOperationQtyRequest(BaseModel):
    to_operation_id: int
    quantity: float = Field(gt=0)
    notes: str | None = None
    idempotency_key: str | None = Field(default=None, max_length=120)


class ReopenOperationRequest(BaseModel):
    reason: str = Field(min_length=3, max_length=500)


class MaterialMovementRequest(BaseModel):
    material_name: str = Field(min_length=1, max_length=160)
    ownership: Literal["customer_owned", "company_owned"] = "customer_owned"
    movement_type: MovementType
    quantity: float = Field(gt=0)
    uom: str = "pcs"
    lot_number: str | None = None
    product_id: int | None = None
    customer_id: int | None = None
    operation_id: int | None = None
    reference_doc: str | None = None
    notes: str | None = None


class QualityInspectionRequest(BaseModel):
    operation_id: int | None = None
    inspected_qty: float = Field(gt=0)
    accepted_qty: float = Field(default=0, ge=0)
    rejected_qty: float = Field(default=0, ge=0)
    rework_qty: float = Field(default=0, ge=0)
    scrap_qty: float = Field(default=0, ge=0)
    defect_reason: str | None = None
    is_reinspection: bool = False
    notes: str | None = None


class AssemblyComponentInput(BaseModel):
    lot_id: int | None = None
    product_id: int | None = None
    component_code: str | None = None
    component_name: str
    qty_per_unit: float = Field(gt=0)
    consumed_qty: float = Field(gt=0)


class AssemblyExecuteRequest(BaseModel):
    operation_id: int | None = None
    output_qty: float = Field(gt=0)
    reject_qty: float = Field(default=0, ge=0)
    components: list[AssemblyComponentInput] = Field(min_length=1)
    notes: str | None = None


class JobDeliveryRequest(BaseModel):
    delivery_type: Literal["customer_return_challan", "finished_goods_dispatch", "hybrid_delivery"] = "customer_return_challan"
    challan_number: str | None = None
    quantity: float = Field(gt=0)
    uom: str = "pcs"
    billing_basis: Literal["service_charge", "product_sale", "mixed_billing"] = "service_charge"
    service_amount: float | None = Field(default=None, ge=0)
    delivery_date: date | None = None
    notes: str | None = None


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _iso(val: Any) -> str | None:
    if val is None:
        return None
    if isinstance(val, (datetime, date)):
        return val.isoformat()
    return str(val)


def _loads_json(val: Any) -> Any:
    if val is None:
        return None
    if isinstance(val, (dict, list)):
        return val
    try:
        return json.loads(val)
    except Exception:
        return None


def _row_to_job_type(r: Any) -> dict[str, Any]:
    return {
        "id": r["id"],
        "industry_id": r["industry_id"],
        "code": r["code"],
        "name": r["name"],
        "description": r["description"],
        "is_active": bool(r["is_active"]),
        "is_system": bool(r["is_system"]),
        "material_ownership_policy": r["material_ownership_policy"],
        "requires_customer_inward": bool(r["requires_customer_inward"]),
        "requires_bom": bool(r["requires_bom"]),
        "requires_routing": bool(r["requires_routing"]),
        "requires_quality_inspection": bool(r["requires_quality_inspection"]),
        "assembly_enabled": bool(r["assembly_enabled"]),
        "partial_transfer_enabled": bool(r["partial_transfer_enabled"]),
        "finished_goods_enabled": bool(r["finished_goods_enabled"]),
        "delivery_mode": r["delivery_mode"],
        "billing_mode": r["billing_mode"],
        "default_routing_template_id": r["default_routing_template_id"],
        "version": int(r["version"] or 1),
    }


async def _fetch_job_scoped(conn: Any, job_id: int, ctx: CncAuthContext) -> Any:
    row = await conn.fetchrow(
        "SELECT * FROM cnc_job WHERE id = $1 AND industry_id = $2 AND is_deleted IS FALSE",
        job_id,
        ctx.industry_id,
    )
    if not row:
        raise HTTPException(status_code=404, detail="Manufacturing job not found.")
    if row["branch_id"] is not None and not check_branch_access(ctx, int(row["branch_id"])):
        raise HTTPException(status_code=404, detail="Manufacturing job not found.")
    return row


async def _build_operations_view(conn: Any, job_id: int) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    op_rows = await conn.fetch(
        """
        SELECT o.*, m.name AS machine_name, m.code AS machine_code, m.machine_type
        FROM mfg_job_operation o
        LEFT JOIN cnc_machine m ON m.id = o.machine_id
        WHERE o.job_id = $1
        ORDER BY o.sequence_order ASC, o.id ASC
        """,
        job_id,
    )
    dep_rows = await conn.fetch(
        "SELECT * FROM mfg_job_operation_dependency WHERE job_id = $1 ORDER BY id ASC",
        job_id,
    )
    assign_rows = await conn.fetch(
        """
        SELECT a.operation_id, u.id AS user_id, u.name, u.email
        FROM mfg_job_operation_assignment a
        JOIN mobile_users u ON u.id = a.user_id
        WHERE a.operation_id = ANY($1::int[])
        """,
        [int(r["id"]) for r in op_rows] or [0],
    )
    assigned_by_op: dict[int, list[dict[str, Any]]] = {}
    for ar in assign_rows:
        assigned_by_op.setdefault(int(ar["operation_id"]), []).append({
            "user_id": ar["user_id"],
            "name": ar["name"],
            "email": ar["email"],
        })

    ops_map: dict[int, dict[str, Any]] = {}
    for r in op_rows:
        oid = int(r["id"])
        ops_map[oid] = {
            "id": oid,
            "job_id": int(r["job_id"]),
            "operation_code": r["operation_code"],
            "operation_name": r["operation_name"],
            "sequence_order": int(r["sequence_order"]),
            "work_center": r["work_center"],
            "machine_id": r["machine_id"],
            "machine_name": r["machine_name"],
            "machine_code": r["machine_code"],
            "machine_type": r["machine_type"],
            "planned_setup_minutes": float(r["planned_setup_minutes"] or 0),
            "planned_cycle_minutes": float(r["planned_cycle_minutes"] or 0),
            "transfer_mode": r["transfer_mode"],
            "is_assembly": bool(r["is_assembly"]),
            "requires_inspection": bool(r["requires_inspection"]),
            "planned_qty": float(r["planned_qty"] or 0),
            "received_qty": float(r["received_qty"] or 0),
            "processed_qty": float(r["processed_qty"] or 0),
            "accepted_qty": float(r["accepted_qty"] or 0),
            "rejected_qty": float(r["rejected_qty"] or 0),
            "rework_qty": float(r["rework_qty"] or 0),
            "scrap_qty": float(r["scrap_qty"] or 0),
            "transferred_qty": float(r["transferred_qty"] or 0),
            "wip_qty": round(max(0.0, float(r["accepted_qty"] or 0) - float(r["transferred_qty"] or 0)), 4),
            "status": r["status"],
            "instructions": r["instructions"],
            "drawing_reference": r["drawing_reference"],
            "started_at": _iso(r["started_at"]),
            "ended_at": _iso(r["ended_at"]),
            "assigned_operators": assigned_by_op.get(oid, []),
        }

    preds_by_op: dict[int, list[dict[str, Any]]] = {}
    deps_list: list[dict[str, Any]] = []
    for dr in dep_rows:
        pred_id = int(dr["predecessor_op_id"])
        succ_id = int(dr["successor_op_id"])
        pred_op = ops_map.get(pred_id)
        if pred_op:
            preds_by_op.setdefault(succ_id, []).append({
                "id": pred_id,
                "operation_code": pred_op["operation_code"],
                "status": pred_op["status"],
                "planned_qty": pred_op["planned_qty"],
                "transferred_qty": pred_op["transferred_qty"],
                "transferred_to_target_qty": float(dr["transferred_qty"] or 0),
                "required_ratio": float(dr["required_ratio"] or 1.0),
            })
        deps_list.append({
            "id": int(dr["id"]),
            "predecessor_op_id": pred_id,
            "successor_op_id": succ_id,
            "predecessor_code": pred_op["operation_code"] if pred_op else None,
            "successor_code": ops_map[succ_id]["operation_code"] if succ_id in ops_map else None,
            "required_ratio": float(dr["required_ratio"] or 1.0),
            "transferred_qty": float(dr["transferred_qty"] or 0),
        })

    ops_list: list[dict[str, Any]] = []
    for oid, op in ops_map.items():
        readiness = compute_operation_readiness(op, preds_by_op.get(oid, []))
        op["is_ready"] = readiness["is_ready"]
        op["computed_status"] = readiness["computed_status"]
        op["available_qty"] = readiness["available_qty"]
        op["blocking_reason"] = readiness.get("blocking_reason")
        ops_list.append(op)

    return ops_list, deps_list


# ---------------------------------------------------------------------------
# 1. Job Types
# ---------------------------------------------------------------------------


@router.get("/job-types")
async def list_job_types(
    include_inactive: bool = False,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.job_type.view")),
):
    async with DatabaseHandler.acquire() as conn:
        query = """
            SELECT * FROM mfg_job_type
            WHERE (industry_id = $1 OR industry_id IS NULL)
        """
        if not include_inactive:
            query += " AND is_active IS TRUE"
        query += " ORDER BY is_system DESC, name ASC"
        rows = await conn.fetch(query, ctx.industry_id)
    return {"status": True, "data": [_row_to_job_type(r) for r in rows]}


@router.post("/job-types")
async def create_job_type(
    payload: JobTypePayload,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.job_type.manage")),
):
    code = payload.code.strip().lower().replace(" ", "_")
    async with DatabaseHandler.acquire() as conn:
        exists = await conn.fetchval(
            "SELECT id FROM mfg_job_type WHERE industry_id = $1 AND code = $2",
            ctx.industry_id,
            code,
        )
        if exists:
            raise HTTPException(status_code=409, detail=f"Job type code '{code}' already exists.")
        row = await conn.fetchrow(
            """
            INSERT INTO mfg_job_type (
                industry_id, code, name, description, is_active, is_system,
                material_ownership_policy, requires_customer_inward, requires_bom,
                requires_routing, requires_quality_inspection, assembly_enabled,
                partial_transfer_enabled, finished_goods_enabled,
                delivery_mode, billing_mode, default_routing_template_id, created_by
            ) VALUES (
                $1,$2,$3,$4,$5,FALSE,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17
            ) RETURNING *
            """,
            ctx.industry_id,
            code,
            payload.name.strip(),
            payload.description,
            payload.is_active,
            payload.material_ownership_policy,
            payload.requires_customer_inward,
            payload.requires_bom,
            payload.requires_routing,
            payload.requires_quality_inspection,
            payload.assembly_enabled,
            payload.partial_transfer_enabled,
            payload.finished_goods_enabled,
            payload.delivery_mode,
            payload.billing_mode,
            payload.default_routing_template_id,
            ctx.user_id,
        )
    return {"status": True, "data": _row_to_job_type(row)}


@router.put("/job-types/{job_type_id}")
async def update_job_type(
    job_type_id: int,
    payload: JobTypePayload,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.job_type.manage")),
):
    async with DatabaseHandler.acquire() as conn:
        existing = await conn.fetchrow(
            "SELECT * FROM mfg_job_type WHERE id = $1 AND industry_id = $2",
            job_type_id,
            ctx.industry_id,
        )
        if not existing:
            raise HTTPException(status_code=404, detail="Custom job type not found for this industry.")
        row = await conn.fetchrow(
            """
            UPDATE mfg_job_type SET
                name=$1, description=$2, is_active=$3,
                material_ownership_policy=$4, requires_customer_inward=$5,
                requires_bom=$6, requires_routing=$7, requires_quality_inspection=$8,
                assembly_enabled=$9, partial_transfer_enabled=$10, finished_goods_enabled=$11,
                delivery_mode=$12, billing_mode=$13, default_routing_template_id=$14,
                version = version + 1, updated_at = now()
            WHERE id = $15 AND industry_id = $16
            RETURNING *
            """,
            payload.name.strip(),
            payload.description,
            payload.is_active,
            payload.material_ownership_policy,
            payload.requires_customer_inward,
            payload.requires_bom,
            payload.requires_routing,
            payload.requires_quality_inspection,
            payload.assembly_enabled,
            payload.partial_transfer_enabled,
            payload.finished_goods_enabled,
            payload.delivery_mode,
            payload.billing_mode,
            payload.default_routing_template_id,
            job_type_id,
            ctx.industry_id,
        )
    return {"status": True, "data": _row_to_job_type(row)}


# ---------------------------------------------------------------------------
# 2. Routing Templates & DAG Validation
# ---------------------------------------------------------------------------


@router.post("/routings/validate-dag")
async def validate_routing_dag(
    payload: ValidateDagRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.routing.view")),
):
    edges = [(d.predecessor_code, d.successor_code) for d in payload.dependencies]
    ok, order, err = validate_dag(payload.operation_codes, edges)
    return {"status": ok, "valid": ok, "topological_order": order, "error": err}


@router.get("/routings")
async def list_routing_templates(
    ctx: CncAuthContext = Depends(require_permission("manufacturing.routing.view")),
):
    async with DatabaseHandler.acquire() as conn:
        tpl_rows = await conn.fetch(
            "SELECT * FROM mfg_routing_template WHERE industry_id = $1 ORDER BY name ASC",
            ctx.industry_id,
        )
        result = []
        for t in tpl_rows:
            ver = await conn.fetchrow(
                """
                SELECT * FROM mfg_routing_template_version
                WHERE template_id = $1 AND version = $2
                """,
                t["id"],
                t["current_version"],
            )
            ops = []
            deps = []
            if ver:
                ops = [dict(r) for r in await conn.fetch(
                    "SELECT * FROM mfg_routing_operation WHERE version_id = $1 ORDER BY sequence_order ASC, id ASC",
                    ver["id"],
                )]
                deps = [dict(r) for r in await conn.fetch(
                    "SELECT * FROM mfg_routing_dependency WHERE version_id = $1 ORDER BY id ASC",
                    ver["id"],
                )]
            result.append({
                "id": t["id"],
                "code": t["code"],
                "name": t["name"],
                "description": t["description"],
                "current_version": int(t["current_version"]),
                "is_active": bool(t["is_active"]),
                "operations": ops,
                "dependencies": deps,
            })
    return {"status": True, "data": result}


@router.post("/routings")
async def create_routing_template(
    payload: RoutingTemplateCreateRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.routing.manage")),
):
    op_codes = [o.operation_code.strip().upper() for o in payload.operations]
    edges = [(d.predecessor_code.strip().upper(), d.successor_code.strip().upper()) for d in payload.dependencies]
    ok, order, err = validate_dag(op_codes, edges)
    if not ok:
        raise HTTPException(status_code=400, detail=err)

    code = payload.code.strip().upper().replace(" ", "_")
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            exists = await conn.fetchval(
                "SELECT id FROM mfg_routing_template WHERE industry_id = $1 AND code = $2",
                ctx.industry_id,
                code,
            )
            if exists:
                raise HTTPException(status_code=409, detail=f"Routing template code '{code}' already exists.")
            tpl = await conn.fetchrow(
                """
                INSERT INTO mfg_routing_template (industry_id, code, name, description, current_version, is_active, created_by)
                VALUES ($1,$2,$3,$4,1,TRUE,$5) RETURNING *
                """,
                ctx.industry_id, code, payload.name.strip(), payload.description, ctx.user_id,
            )
            ver = await conn.fetchrow(
                """
                INSERT INTO mfg_routing_template_version (industry_id, template_id, version, notes, is_published, created_by)
                VALUES ($1,$2,1,$3,TRUE,$4) RETURNING *
                """,
                ctx.industry_id, tpl["id"], payload.notes, ctx.user_id,
            )
            for op in payload.operations:
                await conn.execute(
                    """
                    INSERT INTO mfg_routing_operation (
                        industry_id, version_id, operation_code, operation_name, sequence_order,
                        work_center, default_machine_id, planned_setup_minutes, planned_cycle_minutes,
                        transfer_mode, is_assembly, requires_inspection, qty_multiplier, instructions, drawing_reference
                    ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15)
                    """,
                    ctx.industry_id, ver["id"], op.operation_code.strip().upper(), op.operation_name.strip(),
                    op.sequence_order, op.work_center, op.default_machine_id, op.planned_setup_minutes,
                    op.planned_cycle_minutes, op.transfer_mode, op.is_assembly, op.requires_inspection,
                    op.qty_multiplier, op.instructions, op.drawing_reference,
                )
            for dep in payload.dependencies:
                await conn.execute(
                    """
                    INSERT INTO mfg_routing_dependency (industry_id, version_id, predecessor_code, successor_code, required_ratio)
                    VALUES ($1,$2,$3,$4,$5)
                    ON CONFLICT DO NOTHING
                    """,
                    ctx.industry_id, ver["id"], dep.predecessor_code.strip().upper(),
                    dep.successor_code.strip().upper(), dep.required_ratio,
                )
    return {
        "status": True,
        "data": {"id": tpl["id"], "code": code, "version": 1, "topological_order": order},
    }


@router.post("/routings/{template_id}/versions")
async def create_routing_version(
    template_id: int,
    payload: RoutingVersionCreateRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.routing.manage")),
):
    op_codes = [o.operation_code.strip().upper() for o in payload.operations]
    edges = [(d.predecessor_code.strip().upper(), d.successor_code.strip().upper()) for d in payload.dependencies]
    ok, order, err = validate_dag(op_codes, edges)
    if not ok:
        raise HTTPException(status_code=400, detail=err)

    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            tpl = await conn.fetchrow(
                "SELECT * FROM mfg_routing_template WHERE id = $1 AND industry_id = $2 FOR UPDATE",
                template_id, ctx.industry_id,
            )
            if not tpl:
                raise HTTPException(status_code=404, detail="Routing template not found.")
            new_ver = int(tpl["current_version"]) + 1
            ver = await conn.fetchrow(
                """
                INSERT INTO mfg_routing_template_version (industry_id, template_id, version, notes, is_published, created_by)
                VALUES ($1,$2,$3,$4,TRUE,$5) RETURNING *
                """,
                ctx.industry_id, template_id, new_ver, payload.notes, ctx.user_id,
            )
            for op in payload.operations:
                await conn.execute(
                    """
                    INSERT INTO mfg_routing_operation (
                        industry_id, version_id, operation_code, operation_name, sequence_order,
                        work_center, default_machine_id, planned_setup_minutes, planned_cycle_minutes,
                        transfer_mode, is_assembly, requires_inspection, qty_multiplier, instructions, drawing_reference
                    ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15)
                    """,
                    ctx.industry_id, ver["id"], op.operation_code.strip().upper(), op.operation_name.strip(),
                    op.sequence_order, op.work_center, op.default_machine_id, op.planned_setup_minutes,
                    op.planned_cycle_minutes, op.transfer_mode, op.is_assembly, op.requires_inspection,
                    op.qty_multiplier, op.instructions, op.drawing_reference,
                )
            for dep in payload.dependencies:
                await conn.execute(
                    """
                    INSERT INTO mfg_routing_dependency (industry_id, version_id, predecessor_code, successor_code, required_ratio)
                    VALUES ($1,$2,$3,$4,$5)
                    ON CONFLICT DO NOTHING
                    """,
                    ctx.industry_id, ver["id"], dep.predecessor_code.strip().upper(),
                    dep.successor_code.strip().upper(), dep.required_ratio,
                )
            await conn.execute(
                "UPDATE mfg_routing_template SET current_version = $1, updated_at = now() WHERE id = $2",
                new_ver, template_id,
            )
    return {"status": True, "data": {"template_id": template_id, "version": new_ver, "topological_order": order}}


# ---------------------------------------------------------------------------
# 3. Bills of Materials (BOM)
# ---------------------------------------------------------------------------


@router.get("/boms")
async def list_boms(
    ctx: CncAuthContext = Depends(require_permission("manufacturing.bom.view")),
):
    async with DatabaseHandler.acquire() as conn:
        headers = await conn.fetch(
            "SELECT * FROM mfg_bom_header WHERE industry_id = $1 ORDER BY name ASC, version DESC",
            ctx.industry_id,
        )
        result = []
        for h in headers:
            lines = [dict(r) for r in await conn.fetch(
                "SELECT * FROM mfg_bom_line WHERE bom_id = $1 ORDER BY id ASC", h["id"],
            )]
            result.append({
                "id": h["id"],
                "code": h["code"],
                "name": h["name"],
                "product_id": h["product_id"],
                "version": int(h["version"]),
                "revision_notes": h["revision_notes"],
                "is_active": bool(h["is_active"]),
                "lines": lines,
            })
    return {"status": True, "data": result}


@router.post("/boms")
async def create_bom(
    payload: BomCreateRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.bom.manage")),
):
    code = payload.code.strip().upper().replace(" ", "_")
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            exists = await conn.fetchval(
                "SELECT id FROM mfg_bom_header WHERE industry_id = $1 AND code = $2 AND version = $3",
                ctx.industry_id, code, payload.version,
            )
            if exists:
                raise HTTPException(status_code=409, detail=f"BOM '{code}' v{payload.version} already exists.")
            hdr = await conn.fetchrow(
                """
                INSERT INTO mfg_bom_header (industry_id, code, name, product_id, version, revision_notes, is_active, created_by)
                VALUES ($1,$2,$3,$4,$5,$6,TRUE,$7) RETURNING *
                """,
                ctx.industry_id, code, payload.name.strip(), payload.product_id, payload.version, payload.revision_notes, ctx.user_id,
            )
            for line in payload.lines:
                await conn.execute(
                    """
                    INSERT INTO mfg_bom_line (
                        industry_id, bom_id, component_product_id, component_code, component_name,
                        qty_per_unit, uom, ownership_rule, scrap_allowance_pct, notes
                    ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)
                    """,
                    ctx.industry_id, hdr["id"], line.component_product_id,
                    (line.component_code or "").strip().upper() or None,
                    line.component_name.strip(), line.qty_per_unit, line.uom,
                    line.ownership_rule, line.scrap_allowance_pct, line.notes,
                )
    return {"status": True, "data": {"id": hdr["id"], "code": code, "version": payload.version}}


@router.post("/boms/{bom_id}/readiness")
async def check_bom_readiness(
    bom_id: int,
    available: dict[str, float],
    ctx: CncAuthContext = Depends(require_permission("manufacturing.bom.view")),
):
    async with DatabaseHandler.acquire() as conn:
        hdr = await conn.fetchrow(
            "SELECT * FROM mfg_bom_header WHERE id = $1 AND industry_id = $2",
            bom_id, ctx.industry_id,
        )
        if not hdr:
            raise HTTPException(status_code=404, detail="BOM not found.")
        lines = [dict(r) for r in await conn.fetch(
            "SELECT * FROM mfg_bom_line WHERE bom_id = $1 ORDER BY id ASC", bom_id,
        )]
    normalized_lines = [
        {
            "component_key": l["component_code"] or str(l["component_product_id"] or l["component_name"]),
            "component_name": l["component_name"],
            "qty_per_unit": float(l["qty_per_unit"]),
        }
        for l in lines
    ]
    max_units, breakdown = compute_max_producible_assemblies(normalized_lines, available)
    return {"status": True, "data": {"max_producible_assemblies": max_units, "components": breakdown}}


# ---------------------------------------------------------------------------
# 4. Configurable Job Creation, Detail & Lifecycle
# ---------------------------------------------------------------------------


@router.post("/jobs")
async def create_manufacturing_job(
    payload: CreateMfgJobRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.job.create")),
):
    branch_id = payload.branch_id if payload.branch_id is not None else ctx.branch_id
    if branch_id is not None and not check_branch_access(ctx, int(branch_id)):
        raise HTTPException(status_code=403, detail="Branch access denied.")

    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            jt = await conn.fetchrow(
                "SELECT * FROM mfg_job_type WHERE id = $1 AND (industry_id = $2 OR industry_id IS NULL) AND is_active IS TRUE",
                payload.job_type_id, ctx.industry_id,
            )
            if not jt:
                raise HTTPException(status_code=404, detail="Active Job Type not found.")

            if jt["requires_bom"] and not payload.bom_id:
                raise HTTPException(status_code=400, detail=f"Job Type '{jt['name']}' requires a BOM.")

            routing_template_id = payload.routing_template_id or jt["default_routing_template_id"]
            if jt["requires_routing"] and not routing_template_id:
                raise HTTPException(status_code=400, detail=f"Job Type '{jt['name']}' requires a Routing Template.")

            bom_snapshot_json: str | None = None
            if payload.bom_id:
                bom = await conn.fetchrow(
                    "SELECT * FROM mfg_bom_header WHERE id = $1 AND industry_id = $2",
                    payload.bom_id, ctx.industry_id,
                )
                if not bom:
                    raise HTTPException(status_code=404, detail="BOM not found.")
                bom_lines = [dict(r) for r in await conn.fetch(
                    "SELECT component_product_id, component_code, component_name, qty_per_unit, uom, ownership_rule, scrap_allowance_pct FROM mfg_bom_line WHERE bom_id = $1 ORDER BY id ASC",
                    bom["id"],
                )]
                bom_snapshot_json = json.dumps({
                    "bom_id": bom["id"],
                    "code": bom["code"],
                    "name": bom["name"],
                    "version": int(bom["version"]),
                    "lines": bom_lines,
                })

            jt_snapshot_json = json.dumps(_row_to_job_type(jt))

            job_code = (payload.job_code or "").strip().upper()
            if not job_code:
                seq = await conn.fetchval(
                    "SELECT COUNT(*) + 1 FROM cnc_job WHERE industry_id = $1",
                    ctx.industry_id,
                )
                job_code = f"MFG-{int(seq):04d}"

            ver_row = None
            routing_ops = []
            routing_deps = []
            routing_version_num = None
            if routing_template_id:
                tpl = await conn.fetchrow(
                    "SELECT * FROM mfg_routing_template WHERE id = $1 AND industry_id = $2",
                    routing_template_id, ctx.industry_id,
                )
                if not tpl:
                    raise HTTPException(status_code=404, detail="Routing template not found.")
                routing_version_num = payload.routing_version or int(tpl["current_version"])
                ver_row = await conn.fetchrow(
                    "SELECT * FROM mfg_routing_template_version WHERE template_id = $1 AND version = $2",
                    routing_template_id, routing_version_num,
                )
                if not ver_row:
                    raise HTTPException(status_code=404, detail=f"Routing version {routing_version_num} not found.")
                routing_ops = await conn.fetch(
                    "SELECT * FROM mfg_routing_operation WHERE version_id = $1 ORDER BY sequence_order ASC, id ASC",
                    ver_row["id"],
                )
                routing_deps = await conn.fetch(
                    "SELECT * FROM mfg_routing_dependency WHERE version_id = $1 ORDER BY id ASC",
                    ver_row["id"],
                )

            job_row = await conn.fetchrow(
                """
                INSERT INTO cnc_job (
                    industry_id, branch_id, job_code, title, part_number, description,
                    default_machine_id, target_pieces, completed_pieces, expected_hours,
                    priority, status, due_date, created_by,
                    job_type_id, job_type_code, job_type_snapshot, customer_id, product_id,
                    bom_id, bom_snapshot, routing_template_id, routing_version,
                    drawing_number, drawing_revision, material_ownership, lifecycle_status,
                    planned_start, planned_end, is_routed
                ) VALUES (
                    $1,$2,$3,$4,$5,$6,$7,$8,0,$9,$10,'pending',$11,$12,
                    $13,$14,$15,$16,$17,$18,$19,$20,$21,$22,$23,$24,'draft',$25,$26,$27
                ) RETURNING *
                """,
                ctx.industry_id, branch_id, job_code, payload.title.strip(), payload.part_number,
                payload.description, payload.default_machine_id, payload.target_pieces,
                payload.expected_hours, payload.priority, payload.due_date, ctx.user_id,
                jt["id"], jt["code"], jt_snapshot_json, payload.customer_id, payload.product_id,
                payload.bom_id, bom_snapshot_json, routing_template_id, routing_version_num,
                payload.drawing_number, payload.drawing_revision, jt["material_ownership_policy"],
                payload.planned_start, payload.planned_end, bool(routing_ops),
            )
            job_id = int(job_row["id"])

            for uid in set(payload.assigned_user_ids):
                await conn.execute(
                    """
                    INSERT INTO cnc_job_user_rel (industry_id, job_id, user_id, assigned_by)
                    VALUES ($1,$2,$3,$4) ON CONFLICT DO NOTHING
                    """,
                    ctx.industry_id, job_id, int(uid), ctx.user_id,
                )

            op_id_by_code: dict[str, int] = {}
            for rop in routing_ops:
                planned_qty = round(float(payload.target_pieces) * float(rop["qty_multiplier"] or 1.0), 4)
                jop = await conn.fetchrow(
                    """
                    INSERT INTO mfg_job_operation (
                        industry_id, branch_id, job_id, operation_code, operation_name,
                        sequence_order, work_center, machine_id, planned_setup_minutes,
                        planned_cycle_minutes, transfer_mode, is_assembly, requires_inspection,
                        planned_qty, status, instructions, drawing_reference
                    ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,'pending',$15,$16)
                    RETURNING id
                    """,
                    ctx.industry_id, branch_id, job_id, rop["operation_code"], rop["operation_name"],
                    rop["sequence_order"], rop["work_center"], rop["default_machine_id"] or payload.default_machine_id,
                    rop["planned_setup_minutes"], rop["planned_cycle_minutes"], rop["transfer_mode"],
                    rop["is_assembly"], rop["requires_inspection"], planned_qty,
                    rop["instructions"], rop["drawing_reference"] or payload.drawing_number,
                )
                op_id_by_code[rop["operation_code"]] = int(jop["id"])
                for uid in set(payload.assigned_user_ids):
                    await conn.execute(
                        """
                        INSERT INTO mfg_job_operation_assignment (industry_id, operation_id, user_id, assigned_by)
                        VALUES ($1,$2,$3,$4) ON CONFLICT DO NOTHING
                        """,
                        ctx.industry_id, int(jop["id"]), int(uid), ctx.user_id,
                    )

            for rdep in routing_deps:
                pred_id = op_id_by_code.get(rdep["predecessor_code"])
                succ_id = op_id_by_code.get(rdep["successor_code"])
                if pred_id and succ_id:
                    await conn.execute(
                        """
                        INSERT INTO mfg_job_operation_dependency (
                            industry_id, job_id, predecessor_op_id, successor_op_id, required_ratio, transferred_qty
                        ) VALUES ($1,$2,$3,$4,$5,0)
                        ON CONFLICT DO NOTHING
                        """,
                        ctx.industry_id, job_id, pred_id, succ_id, rdep["required_ratio"],
                    )

            await conn.execute(
                """
                INSERT INTO mfg_operation_event (industry_id, job_id, event_type, actor_user_id, notes)
                VALUES ($1,$2,'job_created',$3,$4)
                """,
                ctx.industry_id, job_id, ctx.user_id, f"Created job {job_code} ({jt['name']})",
            )

    return {"status": True, "data": {"id": job_id, "job_code": job_code, "lifecycle_status": "draft"}}


@router.get("/jobs/{job_id}")
async def get_manufacturing_job_detail(
    job_id: int,
    ctx: CncAuthContext = Depends(require_permission("cnc.job.view")),
):
    async with DatabaseHandler.acquire() as conn:
        job = await _fetch_job_scoped(conn, job_id, ctx)
        ops, deps = await _build_operations_view(conn, job_id)
        movements = [dict(r) for r in await conn.fetch(
            "SELECT * FROM mfg_material_movement WHERE job_id = $1 ORDER BY created_at DESC",
            job_id,
        )]
        lots = [dict(r) for r in await conn.fetch(
            "SELECT * FROM mfg_material_lot WHERE job_id = $1 ORDER BY created_at DESC",
            job_id,
        )]
        inspections = [dict(r) for r in await conn.fetch(
            "SELECT * FROM mfg_quality_inspection WHERE job_id = $1 ORDER BY created_at DESC",
            job_id,
        )]
        deliveries = [dict(r) for r in await conn.fetch(
            "SELECT * FROM mfg_job_delivery WHERE job_id = $1 ORDER BY created_at DESC",
            job_id,
        )]
        assemblies = [dict(r) for r in await conn.fetch(
            "SELECT * FROM mfg_assembly_consumption WHERE job_id = $1 ORDER BY created_at DESC",
            job_id,
        )]
        events = [dict(r) for r in await conn.fetch(
            "SELECT * FROM mfg_operation_event WHERE job_id = $1 ORDER BY created_at DESC LIMIT 100",
            job_id,
        )]

    for coll in (movements, lots, inspections, deliveries, assemblies, events):
        for item in coll:
            for k in list(item.keys()):
                if isinstance(item[k], (datetime, date)):
                    item[k] = item[k].isoformat()

    customer_balance = compute_customer_material_balance(movements)
    total_delivered = sum(float(d["quantity"] or 0) for d in deliveries)

    return {
        "status": True,
        "data": {
            "job": {
                "id": job["id"],
                "job_code": job["job_code"],
                "title": job["title"],
                "part_number": job["part_number"],
                "description": job["description"],
                "branch_id": job["branch_id"],
                "customer_id": job["customer_id"],
                "product_id": job["product_id"],
                "job_type_id": job["job_type_id"],
                "job_type_code": job["job_type_code"],
                "job_type_snapshot": _loads_json(job["job_type_snapshot"]),
                "bom_id": job["bom_id"],
                "bom_snapshot": _loads_json(job["bom_snapshot"]),
                "routing_template_id": job["routing_template_id"],
                "routing_version": job["routing_version"],
                "drawing_number": job["drawing_number"],
                "drawing_revision": job["drawing_revision"],
                "material_ownership": job["material_ownership"],
                "target_pieces": int(job["target_pieces"]),
                "completed_pieces": int(job["completed_pieces"] or 0),
                "expected_hours": float(job["expected_hours"]),
                "priority": job["priority"],
                "status": job["status"],
                "lifecycle_status": job["lifecycle_status"] or "released",
                "is_routed": bool(job["is_routed"]),
                "due_date": _iso(job["due_date"]),
                "planned_start": _iso(job["planned_start"]),
                "planned_end": _iso(job["planned_end"]),
                "actual_start": _iso(job["actual_start"]),
                "actual_end": _iso(job["actual_end"]),
            },
            "operations": ops,
            "dependencies": deps,
            "material_lots": lots,
            "material_movements": movements,
            "customer_material_balance": customer_balance,
            "inspections": inspections,
            "assemblies": assemblies,
            "deliveries": deliveries,
            "total_delivered_qty": round(total_delivered, 4),
            "events": events,
        },
    }


@router.post("/jobs/{job_id}/transition")
async def transition_job_lifecycle(
    job_id: int,
    payload: JobTransitionRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.job.release")),
):
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            job = await _fetch_job_scoped(conn, job_id, ctx)
            current = str(job["lifecycle_status"] or "released")
            target = payload.lifecycle_status
            if not validate_lifecycle_transition(current, target):
                raise HTTPException(
                    status_code=400,
                    detail=f"Invalid lifecycle transition from '{current}' to '{target}'.",
                )

            if target == "completed":
                jt_snap = _loads_json(job["job_type_snapshot"]) or {}
                if jt_snap.get("requires_quality_inspection"):
                    pending_insp = await conn.fetchval(
                        """
                        SELECT COUNT(*) FROM mfg_job_operation o
                        WHERE o.job_id = $1 AND o.requires_inspection IS TRUE
                          AND o.processed_qty > 0
                          AND NOT EXISTS (
                              SELECT 1 FROM mfg_quality_inspection qi WHERE qi.operation_id = o.id
                          )
                        """,
                        job_id,
                    )
                    if int(pending_insp or 0) > 0:
                        raise HTTPException(
                            status_code=400,
                            detail="Cannot complete job while mandatory quality inspections are pending.",
                        )

            legacy_status = LIFECYCLE_TO_LEGACY_STATUS.get(target, job["status"])
            await conn.execute(
                """
                UPDATE cnc_job SET
                    lifecycle_status = $1,
                    status = $2,
                    actual_start = CASE WHEN $1 = 'in_progress' AND actual_start IS NULL THEN now() ELSE actual_start END,
                    actual_end = CASE WHEN $1 IN ('completed','cancelled') THEN now() ELSE actual_end END,
                    updated_at = now()
                WHERE id = $3
                """,
                target, legacy_status, job_id,
            )
            await conn.execute(
                """
                INSERT INTO mfg_operation_event (industry_id, job_id, event_type, actor_user_id, notes)
                VALUES ($1,$2,$3,$4,$5)
                """,
                ctx.industry_id, job_id, f"lifecycle_{target}", ctx.user_id, payload.notes or f"{current} -> {target}",
            )
    return {"status": True, "data": {"job_id": job_id, "lifecycle_status": target, "status": legacy_status}}


# ---------------------------------------------------------------------------
# 5. Operation Assignment, Execution, Transfer & Reopen
# ---------------------------------------------------------------------------


@router.get("/my-operations")
async def list_my_operations(
    ctx: CncAuthContext = Depends(require_permission("manufacturing.operation.execute")),
):
    """Operator-friendly endpoint for Flutter mobile app."""
    async with DatabaseHandler.acquire() as conn:
        op_rows = await conn.fetch(
            """
            SELECT o.*, j.job_code, j.title AS job_title, j.drawing_number, j.drawing_revision,
                   j.lifecycle_status, m.name AS machine_name, m.code AS machine_code,
                   (SELECT ws.id FROM cnc_work_session ws
                    WHERE ws.operation_id = o.id AND ws.user_id = $2 AND ws.status = 'running' LIMIT 1) AS active_session_id
            FROM mfg_job_operation o
            JOIN cnc_job j ON j.id = o.job_id
            LEFT JOIN cnc_machine m ON m.id = o.machine_id
            WHERE o.industry_id = $1
              AND j.is_deleted IS FALSE
              AND COALESCE(j.lifecycle_status, 'released') NOT IN ('cancelled', 'draft')
              AND (
                  $3 IS TRUE
                  OR EXISTS (SELECT 1 FROM mfg_job_operation_assignment a WHERE a.operation_id = o.id AND a.user_id = $2)
                  OR EXISTS (SELECT 1 FROM cnc_job_user_rel r WHERE r.job_id = j.id AND r.user_id = $2)
              )
            ORDER BY j.id DESC, o.sequence_order ASC
            """,
            ctx.industry_id, ctx.user_id, bool(ctx.is_admin or ctx.is_manager),
        )
        job_ids = list({int(r["job_id"]) for r in op_rows})
        ready_map: dict[int, dict[str, Any]] = {}
        for jid in job_ids:
            ops_view, _ = await _build_operations_view(conn, jid)
            for ov in ops_view:
                ready_map[int(ov["id"])] = ov

    data = []
    for r in op_rows:
        oid = int(r["id"])
        ov = ready_map.get(oid, {})
        data.append({
            "id": oid,
            "job_id": int(r["job_id"]),
            "job_code": r["job_code"],
            "job_title": r["job_title"],
            "drawing_number": r["drawing_number"],
            "drawing_revision": r["drawing_revision"],
            "operation_code": r["operation_code"],
            "operation_name": r["operation_name"],
            "work_center": r["work_center"],
            "machine_id": r["machine_id"],
            "machine_name": r["machine_name"],
            "machine_code": r["machine_code"],
            "transfer_mode": r["transfer_mode"],
            "is_assembly": bool(r["is_assembly"]),
            "requires_inspection": bool(r["requires_inspection"]),
            "planned_qty": float(r["planned_qty"] or 0),
            "processed_qty": float(r["processed_qty"] or 0),
            "accepted_qty": float(r["accepted_qty"] or 0),
            "rejected_qty": float(r["rejected_qty"] or 0),
            "rework_qty": float(r["rework_qty"] or 0),
            "scrap_qty": float(r["scrap_qty"] or 0),
            "available_qty": float(ov.get("available_qty", 0)),
            "is_ready": bool(ov.get("is_ready", False)),
            "computed_status": ov.get("computed_status", r["status"]),
            "blocking_reason": ov.get("blocking_reason"),
            "instructions": r["instructions"],
            "active_session_id": r["active_session_id"],
        })
    return {"status": True, "data": data}


@router.post("/operations/{operation_id}/assign")
async def assign_operation(
    operation_id: int,
    payload: AssignOperationRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.operation.assign")),
):
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            op = await conn.fetchrow(
                "SELECT * FROM mfg_job_operation WHERE id = $1 AND industry_id = $2",
                operation_id, ctx.industry_id,
            )
            if not op:
                raise HTTPException(status_code=404, detail="Operation not found.")
            if payload.machine_id is not None:
                await conn.execute(
                    "UPDATE mfg_job_operation SET machine_id = $1, updated_at = now() WHERE id = $2",
                    payload.machine_id, operation_id,
                )
            await conn.execute("DELETE FROM mfg_job_operation_assignment WHERE operation_id = $1", operation_id)
            for uid in set(payload.user_ids):
                await conn.execute(
                    """
                    INSERT INTO mfg_job_operation_assignment (industry_id, operation_id, user_id, assigned_by)
                    VALUES ($1,$2,$3,$4) ON CONFLICT DO NOTHING
                    """,
                    ctx.industry_id, operation_id, int(uid), ctx.user_id,
                )
    return {"status": True, "data": {"operation_id": operation_id, "machine_id": payload.machine_id, "user_ids": payload.user_ids}}


@router.post("/operations/{operation_id}/start")
async def start_operation_session(
    operation_id: int,
    payload: StartOperationRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.operation.execute")),
):
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            if payload.idempotency_key:
                dup = await conn.fetchrow(
                    "SELECT payload_json FROM mfg_operation_event WHERE industry_id = $1 AND idempotency_key = $2",
                    ctx.industry_id, payload.idempotency_key,
                )
                if dup and dup["payload_json"]:
                    return {"status": True, "idempotent_replay": True, "data": json.loads(dup["payload_json"])}

            op = await conn.fetchrow(
                "SELECT * FROM mfg_job_operation WHERE id = $1 AND industry_id = $2 FOR UPDATE",
                operation_id, ctx.industry_id,
            )
            if not op:
                raise HTTPException(status_code=404, detail="Operation not found.")
            job_id = int(op["job_id"])
            await _fetch_job_scoped(conn, job_id, ctx)

            if not (ctx.is_admin or ctx.is_manager):
                is_assigned = await conn.fetchval(
                    """
                    SELECT 1 FROM mfg_job_operation_assignment WHERE operation_id = $1 AND user_id = $2
                    UNION ALL
                    SELECT 1 FROM cnc_job_user_rel WHERE job_id = $3 AND user_id = $2
                    LIMIT 1
                    """,
                    operation_id, ctx.user_id, job_id,
                )
                if not is_assigned:
                    raise HTTPException(status_code=403, detail="You are not assigned to this operation.")

            ops_view, _ = await _build_operations_view(conn, job_id)
            op_view = next((x for x in ops_view if x["id"] == operation_id), None)
            if op_view and not op_view["is_ready"]:
                raise HTTPException(
                    status_code=400,
                    detail=f"Operation is not ready: {op_view.get('blocking_reason') or op_view.get('computed_status')}",
                )

            running = await conn.fetchval(
                "SELECT id FROM cnc_work_session WHERE user_id = $1 AND status = 'running' LIMIT 1",
                ctx.user_id,
            )
            if running:
                raise HTTPException(status_code=409, detail="You already have an active running work session.")

            machine_id = payload.machine_id or op["machine_id"]
            if not machine_id:
                raise HTTPException(status_code=400, detail="A machine must be assigned before starting this operation.")

            ws = await conn.fetchrow(
                """
                INSERT INTO cnc_work_session (
                    industry_id, branch_id, job_id, machine_id, user_id,
                    operation_id, status, started_at, notes, source, idempotency_key
                ) VALUES ($1,$2,$3,$4,$5,$6,'running',now(),$7,$8,$9)
                RETURNING id, started_at
                """,
                ctx.industry_id, op["branch_id"], job_id, int(machine_id),
                ctx.user_id, operation_id, payload.notes, payload.source, payload.idempotency_key,
            )
            await conn.execute(
                """
                UPDATE mfg_job_operation
                SET status = 'running', started_at = COALESCE(started_at, now()), machine_id = $1, updated_at = now()
                WHERE id = $2
                """,
                int(machine_id), operation_id,
            )
            await conn.execute(
                """
                UPDATE cnc_job SET status = 'in_progress', lifecycle_status = 'in_progress',
                    actual_start = COALESCE(actual_start, now()), updated_at = now()
                WHERE id = $1 AND COALESCE(lifecycle_status, 'released') IN ('released', 'confirmed', 'on_hold', 'draft')
                """,
                job_id,
            )
            result = {"session_id": int(ws["id"]), "operation_id": operation_id, "job_id": job_id, "started_at": _iso(ws["started_at"])}
            await conn.execute(
                """
                INSERT INTO mfg_operation_event (industry_id, job_id, operation_id, event_type, actor_user_id, idempotency_key, notes, payload_json)
                VALUES ($1,$2,$3,'operation_started',$4,$5,$6,$7)
                """,
                ctx.industry_id, job_id, operation_id, ctx.user_id, payload.idempotency_key, payload.notes, json.dumps(result),
            )
    return {"status": True, "data": result}


@router.post("/operations/{operation_id}/stop")
async def stop_operation_session(
    operation_id: int,
    payload: StopOperationRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.operation.execute")),
):
    accepted = payload.accepted_qty if payload.accepted_qty is not None else max(
        0.0, payload.processed_qty - payload.rejected_qty - payload.rework_qty - payload.scrap_qty
    )
    ok, err = validate_quantity_disposition(
        payload.processed_qty, accepted, payload.rejected_qty, payload.rework_qty, payload.scrap_qty
    )
    if not ok:
        raise HTTPException(status_code=400, detail=err)

    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            if payload.idempotency_key:
                dup = await conn.fetchrow(
                    "SELECT payload_json FROM mfg_operation_event WHERE industry_id = $1 AND idempotency_key = $2",
                    ctx.industry_id, payload.idempotency_key,
                )
                if dup and dup["payload_json"]:
                    return {"status": True, "idempotent_replay": True, "data": json.loads(dup["payload_json"])}

            op = await conn.fetchrow(
                "SELECT * FROM mfg_job_operation WHERE id = $1 AND industry_id = $2 FOR UPDATE",
                operation_id, ctx.industry_id,
            )
            if not op:
                raise HTTPException(status_code=404, detail="Operation not found.")
            job_id = int(op["job_id"])

            ws = await conn.fetchrow(
                """
                SELECT * FROM cnc_work_session
                WHERE operation_id = $1 AND user_id = $2 AND status = 'running'
                ORDER BY started_at DESC LIMIT 1 FOR UPDATE
                """,
                operation_id, ctx.user_id,
            )
            if not ws:
                raise HTTPException(status_code=404, detail="No running session found for this operation and user.")

            now_utc = datetime.now(UTC)
            duration_sec = max(0, int((now_utc - ws["started_at"]).total_seconds()))
            await conn.execute(
                """
                UPDATE cnc_work_session SET
                    status='completed', ended_at=$1, duration_seconds=$2,
                    pieces_completed=$3, accepted_pieces=$4, rejected_pieces=$5,
                    rework_pieces=$6, scrap_pieces=$7, stop_reason=$8, notes=$9, updated_at=now()
                WHERE id = $10
                """,
                now_utc, duration_sec, int(round(payload.processed_qty)), int(round(accepted)),
                int(round(payload.rejected_qty)), int(round(payload.rework_qty)),
                int(round(payload.scrap_qty)), payload.stop_reason, payload.notes, ws["id"],
            )

            new_status = "completed" if payload.mark_completed else "ready"
            await conn.execute(
                """
                UPDATE mfg_job_operation SET
                    processed_qty = processed_qty + $1,
                    accepted_qty = accepted_qty + $2,
                    rejected_qty = rejected_qty + $3,
                    rework_qty = rework_qty + $4,
                    scrap_qty = scrap_qty + $5,
                    status = $6,
                    ended_at = CASE WHEN $6 = 'completed' THEN now() ELSE ended_at END,
                    updated_at = now()
                WHERE id = $7
                """,
                payload.processed_qty, accepted, payload.rejected_qty, payload.rework_qty,
                payload.scrap_qty, new_status, operation_id,
            )

            result = {
                "session_id": int(ws["id"]),
                "operation_id": operation_id,
                "processed_qty": payload.processed_qty,
                "accepted_qty": accepted,
                "rejected_qty": payload.rejected_qty,
                "rework_qty": payload.rework_qty,
                "scrap_qty": payload.scrap_qty,
                "duration_seconds": duration_sec,
                "status": new_status,
            }
            await conn.execute(
                """
                INSERT INTO mfg_operation_event (industry_id, job_id, operation_id, event_type, quantity, actor_user_id, idempotency_key, notes, payload_json)
                VALUES ($1,$2,$3,'operation_stopped',$4,$5,$6,$7,$8)
                """,
                ctx.industry_id, job_id, operation_id, payload.processed_qty,
                ctx.user_id, payload.idempotency_key, payload.stop_reason, json.dumps(result),
            )
    return {"status": True, "data": result}


@router.post("/operations/{operation_id}/transfer")
async def transfer_operation_quantity(
    operation_id: int,
    payload: TransferOperationQtyRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.operation.transfer")),
):
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            if payload.idempotency_key:
                dup = await conn.fetchrow(
                    "SELECT payload_json FROM mfg_operation_event WHERE industry_id = $1 AND idempotency_key = $2",
                    ctx.industry_id, payload.idempotency_key,
                )
                if dup and dup["payload_json"]:
                    return {"status": True, "idempotent_replay": True, "data": json.loads(dup["payload_json"])}

            src = await conn.fetchrow(
                "SELECT * FROM mfg_job_operation WHERE id = $1 AND industry_id = $2 FOR UPDATE",
                operation_id, ctx.industry_id,
            )
            dst = await conn.fetchrow(
                "SELECT * FROM mfg_job_operation WHERE id = $1 AND industry_id = $2 FOR UPDATE",
                payload.to_operation_id, ctx.industry_id,
            )
            if not src or not dst or src["job_id"] != dst["job_id"]:
                raise HTTPException(status_code=404, detail="Source or target operation not found in the same job.")

            dep = await conn.fetchrow(
                """
                SELECT * FROM mfg_job_operation_dependency
                WHERE job_id = $1 AND predecessor_op_id = $2 AND successor_op_id = $3 FOR UPDATE
                """,
                src["job_id"], operation_id, payload.to_operation_id,
            )
            if not dep:
                raise HTTPException(status_code=400, detail="No dependency link exists between these operations.")

            available_to_transfer = float(src["accepted_qty"] or 0) - float(dep["transferred_qty"] or 0)
            if payload.quantity > available_to_transfer + 1e-6:
                raise HTTPException(
                    status_code=400,
                    detail=f"Cannot transfer {payload.quantity:g}; only {max(0.0, available_to_transfer):g} accepted qty available.",
                )

            if str(dst["transfer_mode"]).lower() == "batch":
                if src["status"] != "completed" and (float(dep["transferred_qty"] or 0) + payload.quantity) < float(src["planned_qty"] or 0):
                    raise HTTPException(
                        status_code=400,
                        detail=f"Target operation '{dst['operation_code']}' requires a full batch before transfer.",
                    )

            await conn.execute(
                "UPDATE mfg_job_operation_dependency SET transferred_qty = transferred_qty + $1 WHERE id = $2",
                payload.quantity, dep["id"],
            )
            await conn.execute(
                "UPDATE mfg_job_operation SET transferred_qty = transferred_qty + $1, updated_at = now() WHERE id = $2",
                payload.quantity, operation_id,
            )
            await conn.execute(
                "UPDATE mfg_job_operation SET received_qty = received_qty + $1, updated_at = now() WHERE id = $2",
                payload.quantity, payload.to_operation_id,
            )
            result = {
                "from_operation_id": operation_id,
                "to_operation_id": payload.to_operation_id,
                "transferred_qty": payload.quantity,
            }
            await conn.execute(
                """
                INSERT INTO mfg_operation_event (industry_id, job_id, operation_id, event_type, quantity, actor_user_id, idempotency_key, notes, payload_json)
                VALUES ($1,$2,$3,'operation_transferred',$4,$5,$6,$7,$8)
                """,
                ctx.industry_id, src["job_id"], operation_id, payload.quantity,
                ctx.user_id, payload.idempotency_key, payload.notes, json.dumps(result),
            )
    return {"status": True, "data": result}


@router.post("/operations/{operation_id}/reopen")
async def reopen_operation(
    operation_id: int,
    payload: ReopenOperationRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.operation.reopen")),
):
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            op = await conn.fetchrow(
                "SELECT * FROM mfg_job_operation WHERE id = $1 AND industry_id = $2 FOR UPDATE",
                operation_id, ctx.industry_id,
            )
            if not op:
                raise HTTPException(status_code=404, detail="Operation not found.")
            await conn.execute(
                "UPDATE mfg_job_operation SET status = 'ready', ended_at = NULL, updated_at = now() WHERE id = $1",
                operation_id,
            )
            await conn.execute(
                """
                INSERT INTO mfg_operation_event (industry_id, job_id, operation_id, event_type, actor_user_id, notes)
                VALUES ($1,$2,$3,'operation_reopened',$4,$5)
                """,
                ctx.industry_id, op["job_id"], operation_id, ctx.user_id, payload.reason,
            )
    return {"status": True, "data": {"operation_id": operation_id, "status": "ready"}}


# ---------------------------------------------------------------------------
# 6. Materials (Customer-Owned & Company-Owned), Quality, Assembly, Delivery
# ---------------------------------------------------------------------------


@router.post("/jobs/{job_id}/materials")
async def record_material_movement(
    job_id: int,
    payload: MaterialMovementRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.material.receive")),
):
    if payload.movement_type in {"company_issue", "consume", "scrap", "loss"} and not ctx.has_permission("manufacturing.material.issue"):
        raise HTTPException(status_code=403, detail="Missing permission: manufacturing.material.issue")

    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            job = await _fetch_job_scoped(conn, job_id, ctx)

            if payload.movement_type in {"customer_return", "scrap", "loss"} and payload.ownership == "customer_owned":
                mv_rows = [dict(r) for r in await conn.fetch(
                    "SELECT ownership, movement_type, quantity FROM mfg_material_movement WHERE job_id = $1",
                    job_id,
                )]
                bal = compute_customer_material_balance(mv_rows)
                if payload.quantity > bal["returnable_qty"] + 1e-6:
                    raise HTTPException(
                        status_code=400,
                        detail=f"Insufficient customer-owned material balance ({bal['returnable_qty']:g} available).",
                    )

            lot_id = None
            if payload.lot_number:
                lot_row = await conn.fetchrow(
                    "SELECT * FROM mfg_material_lot WHERE industry_id = $1 AND lot_number = $2 FOR UPDATE",
                    ctx.industry_id, payload.lot_number.strip(),
                )
                if lot_row:
                    lot_id = int(lot_row["id"])
                    if payload.movement_type in {"customer_inward", "company_issue"}:
                        await conn.execute(
                            "UPDATE mfg_material_lot SET received_qty = received_qty + $1, available_qty = available_qty + $1 WHERE id = $2",
                            payload.quantity, lot_id,
                        )
                    elif payload.movement_type in {"consume", "scrap", "loss", "customer_return", "dispatch"}:
                        if float(lot_row["available_qty"]) < payload.quantity - 1e-6:
                            raise HTTPException(status_code=400, detail="Insufficient quantity in selected material lot.")
                        await conn.execute(
                            "UPDATE mfg_material_lot SET available_qty = available_qty - $1 WHERE id = $2",
                            payload.quantity, lot_id,
                        )
                else:
                    lot_row = await conn.fetchrow(
                        """
                        INSERT INTO mfg_material_lot (
                            industry_id, branch_id, job_id, customer_id, product_id, lot_number,
                            material_name, ownership, uom, received_qty, available_qty, reference_doc, notes, created_by
                        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$10,$11,$12,$13) RETURNING id
                        """,
                        ctx.industry_id, job["branch_id"], job_id, payload.customer_id or job["customer_id"],
                        payload.product_id, payload.lot_number.strip(), payload.material_name.strip(),
                        payload.ownership, payload.uom, payload.quantity, payload.reference_doc, payload.notes, ctx.user_id,
                    )
                    lot_id = int(lot_row["id"])

            mv = await conn.fetchrow(
                """
                INSERT INTO mfg_material_movement (
                    industry_id, branch_id, job_id, operation_id, lot_id, product_id,
                    material_name, ownership, movement_type, quantity, uom, reference_doc, notes, actor_user_id
                ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14) RETURNING *
                """,
                ctx.industry_id, job["branch_id"], job_id, payload.operation_id, lot_id,
                payload.product_id, payload.material_name.strip(), payload.ownership,
                payload.movement_type, payload.quantity, payload.uom, payload.reference_doc, payload.notes, ctx.user_id,
            )
            mv_rows = [dict(r) for r in await conn.fetch(
                "SELECT ownership, movement_type, quantity FROM mfg_material_movement WHERE job_id = $1",
                job_id,
            )]
            balance = compute_customer_material_balance(mv_rows)
    return {"status": True, "data": {"movement_id": int(mv["id"]), "lot_id": lot_id, "customer_balance": balance}}


@router.post("/jobs/{job_id}/inspections")
async def record_quality_inspection(
    job_id: int,
    payload: QualityInspectionRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.quality.inspect")),
):
    ok, err = validate_quantity_disposition(
        payload.inspected_qty, payload.accepted_qty, payload.rejected_qty, payload.rework_qty, payload.scrap_qty
    )
    if not ok:
        raise HTTPException(status_code=400, detail=err)

    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            await _fetch_job_scoped(conn, job_id, ctx)
            row = await conn.fetchrow(
                """
                INSERT INTO mfg_quality_inspection (
                    industry_id, job_id, operation_id, inspected_qty, accepted_qty,
                    rejected_qty, rework_qty, scrap_qty, defect_reason, is_reinspection, inspector_id, notes
                ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12) RETURNING *
                """,
                ctx.industry_id, job_id, payload.operation_id, payload.inspected_qty,
                payload.accepted_qty, payload.rejected_qty, payload.rework_qty, payload.scrap_qty,
                payload.defect_reason, payload.is_reinspection, ctx.user_id, payload.notes,
            )
            await conn.execute(
                """
                INSERT INTO mfg_operation_event (industry_id, job_id, operation_id, event_type, quantity, actor_user_id, notes)
                VALUES ($1,$2,$3,$4,$5,$6,$7)
                """,
                ctx.industry_id, job_id, payload.operation_id,
                "quality_reinspection" if payload.is_reinspection else "quality_inspection",
                payload.inspected_qty, ctx.user_id, payload.defect_reason or payload.notes,
            )
            if payload.scrap_qty > 0:
                await conn.execute(
                    """
                    INSERT INTO mfg_material_movement (
                        industry_id, job_id, operation_id, material_name, ownership, movement_type, quantity, notes, actor_user_id
                    ) SELECT $1, $2, $3, title, COALESCE(material_ownership, 'company_owned'), 'scrap', $4, $5, $6
                      FROM cnc_job WHERE id = $2
                    """,
                    ctx.industry_id, job_id, payload.operation_id, payload.scrap_qty,
                    f"Inspection scrap: {payload.defect_reason or ''}".strip(), ctx.user_id,
                )
    return {"status": True, "data": {"id": int(row["id"]), "accepted_qty": payload.accepted_qty, "rework_qty": payload.rework_qty, "scrap_qty": payload.scrap_qty}}


@router.post("/jobs/{job_id}/assemblies")
async def execute_assembly(
    job_id: int,
    payload: AssemblyExecuteRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.assembly.execute")),
):
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            await _fetch_job_scoped(conn, job_id, ctx)
            for comp in payload.components:
                required_qty = comp.qty_per_unit * payload.output_qty
                if comp.consumed_qty + 1e-6 < required_qty:
                    raise HTTPException(
                        status_code=400,
                        detail=f"Component '{comp.component_name}' requires {required_qty:g} for {payload.output_qty:g} assemblies (provided {comp.consumed_qty:g}).",
                    )
                if comp.lot_id:
                    lot = await conn.fetchrow(
                        "SELECT * FROM mfg_material_lot WHERE id = $1 AND industry_id = $2 FOR UPDATE",
                        comp.lot_id, ctx.industry_id,
                    )
                    if not lot or float(lot["available_qty"]) < comp.consumed_qty - 1e-6:
                        raise HTTPException(
                            status_code=400,
                            detail=f"Insufficient stock in lot for component '{comp.component_name}'.",
                        )
                    await conn.execute(
                        "UPDATE mfg_material_lot SET available_qty = available_qty - $1 WHERE id = $2",
                        comp.consumed_qty, comp.lot_id,
                    )
            row = await conn.fetchrow(
                """
                INSERT INTO mfg_assembly_consumption (
                    industry_id, job_id, operation_id, output_qty, reject_qty, components_json, actor_user_id, notes
                ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8) RETURNING id
                """,
                ctx.industry_id, job_id, payload.operation_id, payload.output_qty, payload.reject_qty,
                json.dumps([c.model_dump() for c in payload.components]), ctx.user_id, payload.notes,
            )
            await conn.execute(
                """
                UPDATE cnc_job SET completed_pieces = completed_pieces + $1, updated_at = now() WHERE id = $2
                """,
                int(round(payload.output_qty)), job_id,
            )
    return {"status": True, "data": {"id": int(row["id"]), "output_qty": payload.output_qty}}


@router.post("/jobs/{job_id}/deliveries")
async def create_job_delivery(
    job_id: int,
    payload: JobDeliveryRequest,
    ctx: CncAuthContext = Depends(require_permission("manufacturing.dispatch.manage")),
):
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            job = await _fetch_job_scoped(conn, job_id, ctx)
            ownership = str(job["material_ownership"] or "company_owned")
            if payload.delivery_type == "customer_return_challan" and ownership in {"customer_owned", "mixed"}:
                mv_rows = [dict(r) for r in await conn.fetch(
                    "SELECT ownership, movement_type, quantity FROM mfg_material_movement WHERE job_id = $1",
                    job_id,
                )]
                bal = compute_customer_material_balance(mv_rows)
                if payload.quantity > bal["returnable_qty"] + 1e-6:
                    raise HTTPException(
                        status_code=400,
                        detail=f"Cannot return {payload.quantity:g}; only {bal['returnable_qty']:g} customer-owned quantity available.",
                    )
            challan = (payload.challan_number or "").strip() or f"CH-{job['job_code']}-{datetime.now(UTC).strftime('%Y%m%d%H%M')}"
            row = await conn.fetchrow(
                """
                INSERT INTO mfg_job_delivery (
                    industry_id, branch_id, job_id, customer_id, challan_number, delivery_type,
                    quantity, uom, billing_basis, service_amount, delivery_date, notes, created_by
                ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13) RETURNING *
                """,
                ctx.industry_id, job["branch_id"], job_id, job["customer_id"], challan,
                payload.delivery_type, payload.quantity, payload.uom, payload.billing_basis,
                payload.service_amount, payload.delivery_date or date.today(), payload.notes, ctx.user_id,
            )
            if payload.delivery_type == "customer_return_challan":
                await conn.execute(
                    """
                    INSERT INTO mfg_material_movement (
                        industry_id, branch_id, job_id, material_name, ownership, movement_type, quantity, uom, reference_doc, notes, actor_user_id
                    ) VALUES ($1,$2,$3,$4,'customer_owned','customer_return',$5,$6,$7,$8,$9)
                    """,
                    ctx.industry_id, job["branch_id"], job_id, job["title"], payload.quantity,
                    payload.uom, challan, payload.notes, ctx.user_id,
                )
    return {"status": True, "data": {"id": int(row["id"]), "challan_number": challan, "quantity": payload.quantity}}


@router.get("/dashboard/summary")
async def manufacturing_dashboard_summary(
    ctx: CncAuthContext = Depends(require_permission("cnc.dashboard.view")),
):
    async with DatabaseHandler.acquire() as conn:
        op_counts = await conn.fetchrow(
            """
            SELECT
                COUNT(*) AS total_operations,
                COUNT(*) FILTER (WHERE status = 'running') AS running_operations,
                COUNT(*) FILTER (WHERE status = 'ready') AS ready_operations,
                COUNT(*) FILTER (WHERE status = 'on_hold') AS on_hold_operations,
                COUNT(*) FILTER (WHERE status = 'completed') AS completed_operations,
                COUNT(*) FILTER (WHERE requires_inspection IS TRUE AND processed_qty > 0
                    AND NOT EXISTS (SELECT 1 FROM mfg_quality_inspection qi WHERE qi.operation_id = mfg_job_operation.id)) AS pending_inspections,
                COALESCE(SUM(GREATEST(0, accepted_qty - transferred_qty)), 0) AS total_wip_qty
            FROM mfg_job_operation
            WHERE industry_id = $1
            """,
            ctx.industry_id,
        )
        cust_mv = [dict(r) for r in await conn.fetch(
            "SELECT ownership, movement_type, quantity FROM mfg_material_movement WHERE industry_id = $1 AND ownership = 'customer_owned'",
            ctx.industry_id,
        )]
        cust_bal = compute_customer_material_balance(cust_mv)
        jobs_by_type = [dict(r) for r in await conn.fetch(
            """
            SELECT COALESCE(job_type_code, 'legacy_single_op') AS job_type_code, COUNT(*) AS count
            FROM cnc_job WHERE industry_id = $1 AND is_deleted IS FALSE
            GROUP BY COALESCE(job_type_code, 'legacy_single_op')
            """,
            ctx.industry_id,
        )]
    return {
        "status": True,
        "data": {
            "total_operations": int(op_counts["total_operations"] or 0),
            "running_operations": int(op_counts["running_operations"] or 0),
            "ready_operations": int(op_counts["ready_operations"] or 0),
            "on_hold_operations": int(op_counts["on_hold_operations"] or 0),
            "completed_operations": int(op_counts["completed_operations"] or 0),
            "pending_inspections": int(op_counts["pending_inspections"] or 0),
            "total_wip_qty": float(op_counts["total_wip_qty"] or 0),
            "customer_material_outstanding": cust_bal["pending_balance_qty"],
            "jobs_by_type": jobs_by_type,
        },
    }
