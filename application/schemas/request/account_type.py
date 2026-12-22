from pydantic import BaseModel, Field, ConfigDict
from typing import Optional


class GetAccountTypeDropdownRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "search_word": ""
        }
    })

    search_word: Optional[str] = Field(None, description="Optional search keyword to filter account types.", examples=[""])
