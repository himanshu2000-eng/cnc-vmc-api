# Nexora ERP API

## Existing local workspace

From `cnc-vmc-api`, use the existing virtual environment and the configured PostgreSQL database. The commands below use port 8001 so the reference API can keep port 8000.

```bash
source venv/bin/activate
ADMIN_WEB_URL=http://127.0.0.1:4201 python -m uvicorn application.api:app --host 127.0.0.1 --port 8001 --reload
```

Use [the Angular instructions](../cnc-vmc-angular/README.md) in a second terminal. Check `http://127.0.0.1:8001/health` after startup.

## First local setup

For a fresh checkout with an existing local PostgreSQL database, create the environment and set `DATABASE_URL` to the Nexora database in your shell. Keep credentials private and URL-encode special characters.

```bash
python3.12 -m venv venv
source venv/bin/activate
python -m pip install -r requirements.txt
python codetopg.py
```

The initializer creates missing tables and columns, migrates legacy geographic references, loads accounting defaults and refreshes database procedures. Back up an existing database before updating its schema. This step has already run for the local `industry_erp_1` database.

To add synthetic demo records on a local development database, run the following command once the administrator exists.

```bash
ALLOW_DEMO_SEED=1 python scripts/seed_demo.py
```

The demo includes two industries with branches, a customer, a vendor, a plan, an active subscription, a recorded subscription payment, accounting choices, a shift template, a draft invoice and a draft bill. The seed is repeatable. The administrator can sign in with a password unless two-factor authentication has been enabled for that account.

## Tests

Set `TEST_DATABASE_URL` to a disposable local PostgreSQL database whose name ends in `_test`. The integration fixture drops and recreates the application tables and reporting views there. Keep this database separate from both ERP workspaces.

```bash
python -m pytest application/tests -q
```
