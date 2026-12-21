from pydantic import BaseModel, Field
from typing import Optional


class GetAdminEmailTemplateRequest(BaseModel):
    code: str = Field(..., min_length=1, description="Template code (e.g. subscription_activation, subscription_payment, admin_notification).")
    template_scope: Optional[str] = Field("admin", description="Template scope ('admin' or 'client').")


class SaveAdminEmailTemplateRequest(BaseModel):
    code: str = Field(..., min_length=1, description="Template code.")
    name: Optional[str] = Field(None, description="Template display name.")
    type: Optional[str] = Field("notification", description="Template category/type.")
    template_scope: Optional[str] = Field("admin", description="Template scope ('admin' or 'client').")
    subject: str = Field(..., description="Email subject line.")
    body_html: str = Field(..., description="Email HTML body.")
    is_active: Optional[bool] = Field(True)
