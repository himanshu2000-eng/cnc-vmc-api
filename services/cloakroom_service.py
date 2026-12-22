"""Cloakroom integration is disabled in Industry ERP."""


async def provision_cloakroom_workspace(*args, **kwargs):
    return {"status": False, "message": "Cloakroom integration disabled."}


async def sync_cloakroom_workspace_access(*args, **kwargs):
    return {"status": False, "message": "Cloakroom integration disabled."}


async def send_cloakroom_workspace_invites(*args, **kwargs):
    return {"status": False, "message": "Cloakroom integration disabled."}


async def remove_cloakroom_workspace_member(*args, **kwargs):
    return {"status": False, "message": "Cloakroom integration disabled."}


async def toggle_cloakroom_member_active(*args, **kwargs):
    return {"status": False, "message": "Cloakroom integration disabled."}


async def sync_cloakroom_member_status(*args, **kwargs):
    return {"status": False, "message": "Cloakroom integration disabled."}


async def get_cloakroom_chat_context(*args, **kwargs):
    return {"status": False, "enabled": False, "message": "Cloakroom integration disabled."}


async def get_cloakroom_workspace_session(*args, **kwargs):
    return {"status": False, "enabled": False, "message": "Cloakroom integration disabled."}


async def sync_cloakroom_member_avatars(*args, **kwargs):
    return {"status": False, "message": "Cloakroom integration disabled."}


async def upload_cloakroom_file(*args, **kwargs):
    return {"status": False, "message": "Cloakroom integration disabled."}


async def send_cloakroom_direct_message(*args, **kwargs):
    return {"status": False, "message": "Cloakroom integration disabled."}
