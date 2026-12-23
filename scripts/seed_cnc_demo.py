"""Seed clearly labeled synthetic CNC/VMC shop-floor demo records.

Requires ALLOW_DEMO_SEED=1 and an existing industry with an active subscription
(for example the industry created by scripts/seed_demo.py).
Repeatable/idempotent: safe to run multiple times.
"""

from __future__ import annotations

import os
import sys
from datetime import UTC, date, datetime, timedelta
from pathlib import Path

from sqlalchemy import create_engine, text

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from config import db_url
from services.hash_service import get_crypt_context
from utils.db_utils import make_safe_url

DEMO_USERS = [
    ("DEMO · Apex Owner (Web)", "owner@demo-apex.local", "Owner@123", "Owner", "+91-9000000001"),
    ("DEMO · Vikram Patel (Manager)", "manager@demo-apex.local", "Manager@123", "Manager", "+91-9000000002"),
    ("DEMO · Rajesh Kumar (Operator)", "rajesh@demo-apex.local", "Operator@123", "User", "+91-9000000003"),
    ("DEMO · Amit Shah (Operator)", "amit@demo-apex.local", "Operator@123", "User", "+91-9000000004"),
]

DEMO_MACHINES = [
    ("CNC-01", "CNC Turning Center 01", "CNC", "Haas", "ST-20", "Primary spindle turning line"),
    ("CNC-02", "CNC Lathe Pro 02", "CNC", "Mazak", "QT-250", "High-precision shaft turning"),
    ("VMC-01", "VMC 3-Axis Mill 01", "VMC", "BFW", "BMV-45", "Flange & bracket milling"),
    ("VMC-02", "VMC 5-Axis Mill 02", "VMC", "DMG Mori", "CMX-50U", "Complex contour machining"),
]

DEMO_JOBS = [
    ("JOB-2026-001", "Flange Housing Machining", "PRT-FLG-410", "CNC-01", 60, 18, 8.0, "high", "in_progress", 2, ["rajesh@demo-apex.local", "amit@demo-apex.local"], "Roughing & finish boring per Rev B drawing"),
    ("JOB-2026-002", "Precision Drive Shaft", "PRT-SHF-220", "CNC-02", 120, 45, 12.0, "urgent", "paused", 1, ["amit@demo-apex.local"], "Tolerance ±0.01 mm on bearing seat"),
    ("JOB-2026-003", "Motor Mounting Bracket", "PRT-BRK-118", "VMC-01", 80, 0, 6.5, "medium", "pending", 4, ["rajesh@demo-apex.local", "amit@demo-apex.local"], "6x M8 tapped holes + pocket finish"),
    ("JOB-2026-004", "Impeller Contour Pass", "PRT-IMP-502", "VMC-02", 24, 0, 10.0, "high", "pending", 5, ["amit@demo-apex.local"], "5-axis finishing pass, inspect surface Ra 1.6"),
    ("JOB-2026-005", "Valve Body Drilling", "PRT-VLV-089", "VMC-01", 40, 40, 5.0, "low", "completed", -1, ["rajesh@demo-apex.local"], "Completed and moved to QC inspection"),
]


def main() -> None:
    if os.getenv("ALLOW_DEMO_SEED") != "1":
        raise SystemExit("Set ALLOW_DEMO_SEED=1 to seed synthetic CNC/VMC demo data.")

    engine = create_engine(make_safe_url(db_url))
    crypt = get_crypt_context()

    with engine.begin() as conn:
        industry_row = conn.execute(text("""
            SELECT i.id, i.name
            FROM industry i
            JOIN subscriptions s ON s.industry_id = i.id
            JOIN subscriptions_status_master st ON st.id = s.status_id
            WHERE LOWER(TRIM(st.name)) IN ('active', 'live')
              AND s.end_date > CURRENT_DATE
            ORDER BY i.id ASC
            LIMIT 1
        """)).mappings().first()
        if not industry_row:
            raise SystemExit("No industry with an active subscription found. Run seed_demo.py first.")
        industry_id = int(industry_row["id"])
        branch_id = conn.execute(text("""
            SELECT id FROM industry_branch
            WHERE industry_id = :iid AND COALESCE(is_deleted, FALSE) IS FALSE
            ORDER BY is_default DESC, id ASC LIMIT 1
        """), {"iid": industry_id}).scalar()

        client_type_id = conn.execute(
            text("SELECT id FROM user_type WHERE LOWER(TRIM(name)) = 'client' LIMIT 1")
        ).scalar_one()

        role_ids: dict[str, int] = {}
        for role_name in ("Owner", "Manager", "User"):
            rid = conn.execute(
                text("SELECT id FROM user_role WHERE LOWER(TRIM(name)) = LOWER(:r) AND industry_id IS NULL LIMIT 1"),
                {"r": role_name},
            ).scalar_one_or_none()
            if rid is None:
                raise SystemExit(f"Missing client role '{role_name}'. Run init_db.py first.")
            role_ids[role_name] = int(rid)

        user_ids: dict[str, int] = {}
        for name, email, password, role_name, mobile in DEMO_USERS:
            rid = role_ids[role_name]
            uid = conn.execute(
                text("SELECT id FROM mobile_users WHERE LOWER(email) = LOWER(:e) LIMIT 1"),
                {"e": email},
            ).scalar_one_or_none()
            if uid is None:
                uid = conn.execute(
                    text("""
                        INSERT INTO mobile_users (
                            name, email, password, type_id, user_role_id, industry_id,
                            selected_branch_id, mobile_number, is_active, two_factor_authentication
                        )
                        VALUES (:name, :email, :pw, :tid, :rid, :iid, :bid, :mob, TRUE, FALSE)
                        RETURNING id
                    """),
                    {
                        "name": name,
                        "email": email,
                        "pw": crypt.hash(password),
                        "tid": client_type_id,
                        "rid": rid,
                        "iid": industry_id,
                        "bid": branch_id,
                        "mob": mobile,
                    },
                ).scalar_one()
            user_ids[email] = int(uid)

            rel_exists = conn.execute(
                text("""
                    SELECT id FROM mobile_users_industry_rel
                    WHERE industry_id = :iid AND mobile_user_id = :uid LIMIT 1
                """),
                {"iid": industry_id, "uid": uid},
            ).scalar_one_or_none()
            if rel_exists is None:
                conn.execute(
                    text("""
                        INSERT INTO mobile_users_industry_rel (
                            industry_id, mobile_user_id, user_role_id, has_all_branch_access
                        )
                        VALUES (:iid, :uid, :rid, TRUE)
                    """),
                    {"iid": industry_id, "uid": uid, "rid": rid},
                )

        manager_id = user_ids["manager@demo-apex.local"]

        machine_ids: dict[str, int] = {}
        for code, name, mtype, mfg, model, notes in DEMO_MACHINES:
            mid = conn.execute(
                text("SELECT id FROM cnc_machine WHERE industry_id = :iid AND code = :code LIMIT 1"),
                {"iid": industry_id, "code": code},
            ).scalar_one_or_none()
            if mid is None:
                mid = conn.execute(
                    text("""
                        INSERT INTO cnc_machine (
                            industry_id, branch_id, name, code, machine_type,
                            manufacturer, model_number, notes, is_active, is_deleted,
                            created_by, created_at, updated_at
                        )
                        VALUES (:iid, :bid, :name, :code, :mtype, :mfg, :model, :notes,
                                TRUE, FALSE, :cb, now(), now())
                        RETURNING id
                    """),
                    {
                        "iid": industry_id, "bid": branch_id, "name": name, "code": code,
                        "mtype": mtype, "mfg": mfg, "model": model, "notes": notes, "cb": manager_id,
                    },
                ).scalar_one()
            machine_ids[code] = int(mid)

        # Multi-machine <-> multi-user assignments
        machine_assignments = {
            "CNC-01": ["rajesh@demo-apex.local", "amit@demo-apex.local"],
            "CNC-02": ["amit@demo-apex.local"],
            "VMC-01": ["rajesh@demo-apex.local", "amit@demo-apex.local"],
            "VMC-02": ["amit@demo-apex.local"],
        }
        for code, emails in machine_assignments.items():
            mid = machine_ids[code]
            for email in emails:
                conn.execute(
                    text("""
                        INSERT INTO cnc_machine_user_rel (industry_id, machine_id, user_id, assigned_by, created_at)
                        VALUES (:iid, :mid, :uid, :cb, now())
                        ON CONFLICT (machine_id, user_id) DO NOTHING
                    """),
                    {"iid": industry_id, "mid": mid, "uid": user_ids[email], "cb": manager_id},
                )

        job_ids: dict[str, int] = {}
        today = date.today()
        for (
            jcode, title, part_no, mcode, target, completed, exp_hrs, prio, status, due_offset, assignees, desc
        ) in DEMO_JOBS:
            jid = conn.execute(
                text("SELECT id FROM cnc_job WHERE industry_id = :iid AND job_code = :jc LIMIT 1"),
                {"iid": industry_id, "jc": jcode},
            ).scalar_one_or_none()
            if jid is None:
                jid = conn.execute(
                    text("""
                        INSERT INTO cnc_job (
                            industry_id, branch_id, job_code, title, part_number, description,
                            default_machine_id, target_pieces, completed_pieces, expected_hours,
                            priority, status, due_date, created_by, is_deleted, created_at, updated_at
                        )
                        VALUES (:iid, :bid, :jc, :title, :part, :desc, :mid, :tgt, :comp, :eh,
                                :prio, :st, :due, :cb, FALSE, now(), now())
                        RETURNING id
                    """),
                    {
                        "iid": industry_id, "bid": branch_id, "jc": jcode, "title": title,
                        "part": part_no, "desc": desc, "mid": machine_ids[mcode],
                        "tgt": target, "comp": completed, "eh": exp_hrs, "prio": prio,
                        "st": status, "due": today + timedelta(days=due_offset), "cb": manager_id,
                    },
                ).scalar_one()
            job_ids[jcode] = int(jid)

            for email in assignees:
                conn.execute(
                    text("""
                        INSERT INTO cnc_job_user_rel (industry_id, job_id, user_id, assigned_by, created_at)
                        VALUES (:iid, :jid, :uid, :cb, now())
                        ON CONFLICT (job_id, user_id) DO NOTHING
                    """),
                    {"iid": industry_id, "jid": jid, "uid": user_ids[email], "cb": manager_id},
                )

        # Seed 2 historical stopped sessions and 1 active running session if none exist yet.
        existing_sessions = conn.execute(
            text("SELECT COUNT(*) FROM cnc_work_session WHERE industry_id = :iid"),
            {"iid": industry_id},
        ).scalar_one()
        if int(existing_sessions) == 0:
            now = datetime.now(UTC)
            conn.execute(
                text("""
                    INSERT INTO cnc_work_session (
                        industry_id, branch_id, job_id, machine_id, user_id, status,
                        started_at, ended_at, duration_seconds, pieces_completed, stop_reason, notes, source,
                        created_at, updated_at
                    )
                    VALUES
                    (:iid, :bid, :j5, :vmc1, :rajesh, 'stopped', :s1, :e1, 16200, 40, 'Job Completed', 'Passed first-article check', 'mobile', now(), now()),
                    (:iid, :bid, :j2, :cnc2, :amit, 'stopped', :s2, :e2, 14400, 45, 'Shift End', 'Tool insert replaced before pause', 'mobile', now(), now()),
                    (:iid, :bid, :j1, :cnc1, :rajesh, 'running', :s3, NULL, NULL, 0, NULL, 'Active morning production run', 'mobile', now(), now())
                """),
                {
                    "iid": industry_id,
                    "bid": branch_id,
                    "j1": job_ids["JOB-2026-001"],
                    "j2": job_ids["JOB-2026-002"],
                    "j5": job_ids["JOB-2026-005"],
                    "cnc1": machine_ids["CNC-01"],
                    "cnc2": machine_ids["CNC-02"],
                    "vmc1": machine_ids["VMC-01"],
                    "rajesh": user_ids["rajesh@demo-apex.local"],
                    "amit": user_ids["amit@demo-apex.local"],
                    "s1": now - timedelta(days=1, hours=6),
                    "e1": now - timedelta(days=1, hours=1, minutes=30),
                    "s2": now - timedelta(hours=6),
                    "e2": now - timedelta(hours=2),
                    "s3": now - timedelta(minutes=42),
                },
            )

        # Seed 3 synthetic breaks (2 ended, 1 active) if none exist yet.
        existing_breaks = conn.execute(
            text("SELECT COUNT(*) FROM cnc_job_break WHERE industry_id = :iid"),
            {"iid": industry_id},
        ).scalar_one()
        if int(existing_breaks) == 0:
            now = datetime.now(UTC)
            conn.execute(
                text("""
                    INSERT INTO cnc_job_break (
                        industry_id, branch_id, job_id, machine_id, user_id,
                        reason, notes, started_at, ended_at, duration_seconds, status,
                        created_at, updated_at
                    )
                    VALUES
                    (:iid, :bid, :j5, :vmc1, :rajesh, 'Tea Break', '15 min evening tea break', :b1s, :b1e, 900, 'ended', now(), now()),
                    (:iid, :bid, :j1, :cnc1, :rajesh, 'Lunch Break', 'Lunch break before setup pass', :b2s, :b2e, 1800, 'ended', now(), now()),
                    (:iid, :bid, :j2, :cnc2, :amit, 'Shift End', 'Tool insert replaced before pause', :b3s, NULL, NULL, 'active', now(), now())
                """),
                {
                    "iid": industry_id,
                    "bid": branch_id,
                    "j1": job_ids["JOB-2026-001"],
                    "j2": job_ids["JOB-2026-002"],
                    "j5": job_ids["JOB-2026-005"],
                    "cnc1": machine_ids["CNC-01"],
                    "cnc2": machine_ids["CNC-02"],
                    "vmc1": machine_ids["VMC-01"],
                    "rajesh": user_ids["rajesh@demo-apex.local"],
                    "amit": user_ids["amit@demo-apex.local"],
                    "b1s": now - timedelta(days=1, hours=4),
                    "b1e": now - timedelta(days=1, hours=3, minutes=45),
                    "b2s": now - timedelta(hours=2),
                    "b2e": now - timedelta(hours=1, minutes=30),
                    "b3s": now - timedelta(minutes=35),
                },
            )

    print(f"CNC/VMC demo data seeded cleanly into industry #{industry_id} ({industry_row['name']}).")
    for name, email, password, role_name, _ in DEMO_USERS:
        print(f"  - [{role_name}] {email} / {password} ({name})")


if __name__ == "__main__":
    main()
