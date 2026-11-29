"""
grocery-ops-watcher — the one watcher that lives outside Snowflake.

Every day it asks Snowflake one question — "has the ops supervisor run in the
last 26 hours?" — through the SQL API with a dedicated read-only key-pair user,
and emails the owner through SNS if the answer is no (or if Snowflake cannot be
reached). Snowflake watches AWS (expected ingestion runs); this watches
Snowflake. Neither is trusted to watch itself.

Since 2026-11-29 it also turns CloudWatch alarm events into the same kind of
email (invoke it as an alarm action, or subscribe it to the alarm's SNS topic),
so every AWS message the owner receives reads the same way:

    WHAT HAPPENED / DO YOU NEED TO DO ANYTHING? / WHAT TO DO / IF YOU DO
    NOTHING / SHOPPERS / DETAILS FOR DEBUGGING

SNS email is plain text with a 100-character subject, so that is the format.

Events it understands:
  {}                                  scheduled heartbeat check (EventBridge Scheduler)
  {"alarmData": {...}}                CloudWatch alarm invoking the Lambda directly
  {"Records": [{"Sns": {...}}]}       CloudWatch alarm via an SNS subscription
  {"dry_run": true}                   render every message with sample data; send nothing
  {"test": "silent" | "unreachable" | "alarm"}   send one sample email, marked SAMPLE

Deploy (owner, once):
  1. Snowflake, as ACCOUNTADMIN (see README.md next to this file): create user
     SVC_OPS_WATCHER with an RSA public key, role GROCERY_OPS_WATCHER with
     SELECT on GROCERY_OPS.V_WATCHER_HEARTBEAT only, and USAGE on GROCERY_OPS_WH.
  2. AWS: store the private key in Secrets Manager as `grocery/ops-watcher`
     (fields: account, user, private_key_pem, warehouse); create SNS topic
     `grocery-ops-alerts` with the owner's address subscribed; create this
     Lambda (python3.12, 256 MB, 60 s, env SECRET_ID + SNS_TOPIC_ARN) with
     a role that may read that secret and publish to that topic; schedule it
     with EventBridge Scheduler daily 09:00 America/New_York.
Dependencies: PyJWT + cryptography (bundled in the zip), boto3 (built in).
"""

import base64
import datetime as dt
import hashlib
import json
import os
import time
import urllib.error
import urllib.request
import zoneinfo

import boto3

SECRET_ID = os.environ.get("SECRET_ID", "grocery/ops-watcher")
SNS_TOPIC_ARN = os.environ["SNS_TOPIC_ARN"]
MAX_SILENCE_HOURS = float(os.environ.get("MAX_SILENCE_HOURS", "26"))
QUERY = "SELECT HOURS_SINCE_SUPERVISOR, LAST_SUPERVISOR_RUN, LAST_STATUS FROM GROCERYDBTPROJECT.GROCERY_OPS.V_WATCHER_HEARTBEAT"
ET = zoneinfo.ZoneInfo("America/New_York")
PREFIX = "[Grocery ops]"


# ---------------------------------------------------------------------------
# Snowflake heartbeat
# ---------------------------------------------------------------------------
def _jwt(account: str, user: str, private_key_pem: str) -> str:
    """Snowflake key-pair JWT: iss = ACCOUNT.USER.SHA256:<public key fingerprint>."""
    import jwt  # PyJWT
    from cryptography.hazmat.primitives import serialization

    key = serialization.load_pem_private_key(private_key_pem.encode(), password=None)
    pub = key.public_key().public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
    fp = "SHA256:" + base64.b64encode(hashlib.sha256(pub).digest()).decode()
    acct, usr = account.upper(), user.upper()
    now = int(time.time())
    return jwt.encode({"iss": f"{acct}.{usr}.{fp}", "sub": f"{acct}.{usr}", "iat": now, "exp": now + 3000}, key, algorithm="RS256")


def _query(secret: dict) -> dict:
    token = _jwt(secret["account"], secret["user"], secret["private_key_pem"])
    url = f"https://{secret['account']}.snowflakecomputing.com/api/v2/statements"
    body = json.dumps({"statement": QUERY, "warehouse": secret.get("warehouse", "GROCERY_OPS_WH"), "timeout": 50}).encode()
    req = urllib.request.Request(url, data=body, method="POST", headers={
        "Authorization": f"Bearer {token}", "Content-Type": "application/json", "Accept": "application/json",
        "X-Snowflake-Authorization-Token-Type": "KEYPAIR_JWT", "User-Agent": "grocery-ops-watcher/1.1",
    })
    with urllib.request.urlopen(req, timeout=55) as r:
        data = json.loads(r.read())
    row = data["data"][0]
    return {"hours_since": float(row[0]) if row[0] is not None else None, "last_run": row[1], "last_status": row[2]}


# ---------------------------------------------------------------------------
# Messages: one shape for every email
# ---------------------------------------------------------------------------
def _now_et() -> str:
    return dt.datetime.now(ET).strftime("%a %d %b %Y, %H:%M ET")


def _compose(*, headline: str, happened: str, act: str, steps: list[str], if_nothing: str, shoppers: str, details: str, sample: bool = False) -> tuple[str, str]:
    """Return (subject, body). Subject <= 100 chars; body plain text, phone-width lines."""
    subject = f"{PREFIX} {'SAMPLE: ' if sample else ''}{headline}"[:100]
    lines = [
        "GROCERY PRICE PROJECT  ·  OPS WATCHER (AWS)",
        _now_et(),
        "",
    ]
    if sample:
        lines += ["THIS IS A SAMPLE. Nothing is wrong. It shows what a real alert looks like.", ""]
    lines += [
        "WHAT HAPPENED",
        happened,
        "",
        "DO YOU NEED TO DO ANYTHING?",
        act,
        "",
        "WHAT TO DO",
    ]
    lines += [f"{i}. {s}" for i, s in enumerate(steps, 1)]
    lines += [
        "",
        "IF YOU DO NOTHING",
        if_nothing,
        "",
        "SHOPPERS (the two apps)",
        shoppers,
        "",
        "DETAILS FOR DEBUGGING",
        details,
        "",
        "--",
        "Sent by the AWS Lambda grocery-ops-watcher (us-east-1). It checks Snowflake every day at 09:00 ET",
        "and emails only when something needs you. Code: Orchestration/ops-watcher/handler.py. Runbook: Agent/ops/README.md.",
    ]
    return subject, "\n".join(lines)


def _msg_silent(hb: dict, sample: bool = False) -> tuple[str, str]:
    hours = hb.get("hours_since")
    last_run = hb.get("last_run") or "never"
    days = f"{hours / 24:.1f} days" if hours and hours >= 48 else (f"{hours:.0f} hours" if hours else "an unknown time")
    return _compose(
        sample=sample,
        headline="Action needed today: the daily ops check has not run",
        happened=(f"Snowflake's ops layer has been silent for {days}. The supervisor agent, which checks the pipeline every morning "
                  f"at 07:00 ET, last ran {last_run} (status: {hb.get('last_status') or 'unknown'}). The watcher allows {MAX_SILENCE_HOURS:g} hours."),
        act="YES, today. The price pipeline is probably fine, but nothing is watching it for failures or spend until this is fixed.",
        steps=[
            "In Snowsight as ACCOUNTADMIN, see whether the task is suspended:  SHOW TASKS IN SCHEMA GROCERYDBTPROJECT.GROCERY_OPS;",
            "If TASK_OPS_DAILY shows state 'suspended':  ALTER TASK GROCERYDBTPROJECT.GROCERY_OPS.TASK_OPS_DAILY RESUME;",
            ("If it is 'started', read the last error:  SELECT NAME, STATE, ERROR_MESSAGE FROM TABLE(GROCERYDBTPROJECT.INFORMATION_SCHEMA.TASK_HISTORY("
             "SCHEDULED_TIME_RANGE_START => DATEADD(day, -3, CURRENT_TIMESTAMP()))) WHERE SCHEMA_NAME = 'GROCERY_OPS' ORDER BY SCHEDULED_TIME DESC;"),
            ("Check the ops budget:  SHOW RESOURCE MONITORS LIKE 'GROCERY_OPS_MONITOR';  If used_credits is at the quota, the ops warehouse is "
             "suspended until the month resets; raise the quota (ALTER RESOURCE MONITOR ... SET CREDIT_QUOTA = ...) or wait."),
            "Run the check by hand to confirm the fix:  EXECUTE TASK GROCERYDBTPROJECT.GROCERY_OPS.TASK_OPS_DAILY;  A supervisor email should arrive within 10 minutes.",
        ],
        if_nothing="You get this email again every morning. Kroger and Walmart collection, the dbt tables and the apps keep running on their own; a failure there would go unnoticed.",
        shoppers="No impact. Prices and the apps are unaffected by the ops layer.",
        details=(f"heartbeat view: GROCERYDBTPROJECT.GROCERY_OPS.V_WATCHER_HEARTBEAT\nhours_since_supervisor: {hours}\nlast_supervisor_run: {last_run}\n"
                 f"last_status: {hb.get('last_status')}\nmax_silence_hours: {MAX_SILENCE_HOURS:g}\nrunbook topic: component_silent / forecast_task_failed"),
    )


def _msg_unreachable(err: Exception, sample: bool = False) -> tuple[str, str]:
    text = repr(err)
    if isinstance(err, urllib.error.HTTPError) and err.code in (401, 403):
        why = ("Snowflake refused the watcher's login (HTTP %d). The service user SVC_OPS_WATCHER, its RSA key, or the role "
               "GROCERY_OPS_WATCHER has probably changed." % err.code)
        act = "YES. Until the login works, nothing outside Snowflake is checking that the ops layer is alive."
        steps = [
            "In Snowsight as ACCOUNTADMIN:  DESC USER SVC_OPS_WATCHER;  RSA_PUBLIC_KEY_FP must be set and DISABLED must be false.",
            "SHOW GRANTS TO ROLE GROCERY_OPS_WATCHER;  must include SELECT on GROCERY_OPS.V_WATCHER_HEARTBEAT and USAGE on warehouse GROCERY_OPS_WH.",
            "In AWS Secrets Manager, secret grocery/ops-watcher: account, user and private_key_pem must match the user above (the key pair is in ~/.snowflake/ops_watcher_rsa_key.*).",
            "Re-run the watcher from the Lambda console (Test with event {}) and expect {\"ok\": true}.",
        ]
    elif isinstance(err, urllib.error.HTTPError):
        why = f"Snowflake answered the watcher with HTTP {err.code}. The account may be unavailable or the SQL API endpoint changed."
        act = "Probably not today. If this repeats tomorrow, yes."
        steps = ["Check https://status.snowflake.com for the account's region.",
                 "If Snowflake is healthy, re-run the watcher from the Lambda console (Test with event {}) and read the error in CloudWatch Logs /aws/lambda/grocery-ops-watcher."]
    else:
        why = "The watcher could not reach Snowflake at all (network error or timeout from AWS)."
        act = "Probably not today. If this repeats tomorrow, yes."
        steps = ["Check https://status.snowflake.com.",
                 "Confirm the account locator in secret grocery/ops-watcher still matches the account URL.",
                 "Re-run the watcher from the Lambda console (Test with event {})."]
    return _compose(
        sample=sample,
        headline="Action needed: the AWS watcher cannot reach Snowflake",
        happened=why,
        act=act,
        steps=steps,
        if_nothing="The Snowflake side (alerts, sensors, agents) still runs on its own; only the outside check is blind. This email repeats daily while the problem lasts.",
        shoppers="No impact.",
        details=f"error: {text[:600]}\nquery: {QUERY}",
    )


def _msg_alarm(name: str, state: str, reason: str, description: str, sample: bool = False) -> tuple[str, str]:
    if name == "grocery-ingest-friday-never-started":
        if state == "ALARM":
            return _compose(
                sample=sample,
                headline="Action needed this week: the Friday price collection did not start",
                happened=("For seven days in a row AWS has not started any grocery collection job. The Friday 17:00 ET Kroger/Walmart run and the "
                          "Saturday continuation are scheduled by EventBridge Scheduler, and it has not even attempted them."),
                act="YES, before next Friday 17:00 ET, so that at most one week of prices is missed.",
                steps=[
                    "AWS console > EventBridge > Scheduler > Schedules: grocery-ingest-friday-full and grocery-ingest-saturday-continue must both be ENABLED.",
                    "SQS > grocery-ingest-dlq: open a message; it holds the exact RunTask error (task definition revision gone, subnets/security group, or the IAM pass role).",
                    "Fix the cause (usually the task definition revision or the scheduler role), then check next Friday evening that GROCERYDBTPROJECT.JOB_PERFORMANCE.ORCHESTRATION_JOB_RUNS has a new row.",
                    "Do NOT start friday_full by hand on the same day as a scheduled run: Kroger allows 10,000 calls a day and the two runs would collide (runbook: kroger_budget_collision).",
                ],
                if_nothing="Prices stop updating. The apps keep showing the last collected week and the Snowflake sensors raise run_missing every Saturday. Past prices cannot be back-filled; the APIs only return today's.",
                shoppers="Prices go stale after a week. 'Good time to buy' and basket alerts fall silent until collection resumes.",
                details=f"alarm: {name}\nstate: {state}\nreason: {reason}\nruns table: GROCERYDBTPROJECT.JOB_PERFORMANCE.ORCHESTRATION_JOB_RUNS\nruntime schedules: Orchestration/friday-schedule.json, saturday-schedule.json\nrunbook topic: scheduler_drop",
            )
        return _compose(
            sample=sample,
            headline="Resolved: collection jobs are being scheduled again",
            happened="AWS has started a grocery collection job again; the earlier alarm has cleared.",
            act="NO. This is for your information.",
            steps=["Nothing. On Saturday, confirm the week's run in ORCHESTRATION_JOB_RUNS if you want to be sure."],
            if_nothing="Nothing happens.", shoppers="None.",
            details=f"alarm: {name}\nstate: {state}\nreason: {reason}",
        )
    # any other alarm: plain words from its description, plus the raw reason
    return _compose(
        sample=sample,
        headline=f"{'Action needed' if state == 'ALARM' else 'Resolved'}: {name}",
        happened=description or f"CloudWatch alarm {name} changed to {state}.",
        act="YES, have a look today." if state == "ALARM" else "NO. This is for your information.",
        steps=["Open the alarm in the CloudWatch console and read its description for the fix.",
               "Check Agent/ops/README.md for a matching runbook topic."],
        if_nothing="The condition stays until someone looks.", shoppers="Depends on the alarm; see the description.",
        details=f"alarm: {name}\nstate: {state}\nreason: {reason}",
    )


def _alarm_from_event(event: dict) -> dict | None:
    """Normalise a CloudWatch alarm event (direct Lambda action or SNS record) to {name, state, reason, description}."""
    if "alarmData" in event:  # direct alarm action
        ad = event["alarmData"]
        return {"name": ad.get("alarmName", "?"), "state": (ad.get("state") or {}).get("value", "?"),
                "reason": (ad.get("state") or {}).get("reason", ""), "description": (ad.get("configuration") or {}).get("description", "")}
    recs = event.get("Records") or []
    for r in recs:
        try:
            m = json.loads(r["Sns"]["Message"])
        except Exception:
            continue
        if "AlarmName" in m:
            return {"name": m["AlarmName"], "state": m.get("NewStateValue", "?"), "reason": m.get("NewStateReason", ""), "description": m.get("AlarmDescription", "")}
    return None


def _notify(subject: str, message: str) -> None:
    boto3.client("sns").publish(TopicArn=SNS_TOPIC_ARN, Subject=subject[:100], Message=message)


# ---------------------------------------------------------------------------
def lambda_handler(event, context):
    event = event or {}

    if event.get("dry_run"):
        samples = {
            "silent": _msg_silent({"hours_since": 31.4, "last_run": "2026-11-28 07:03 ET", "last_status": "success"}, sample=True),
            "unreachable": _msg_unreachable(urllib.error.HTTPError("https://x", 401, "Unauthorized", {}, None), sample=True),
            "alarm": _msg_alarm("grocery-ingest-friday-never-started", "ALARM", "Threshold Crossed: 7 datapoints were less than the threshold (1.0).", "", sample=True),
        }
        return {k: {"subject": s, "body": b} for k, (s, b) in samples.items()}

    if event.get("test") in ("silent", "unreachable", "alarm"):
        kind = event["test"]
        if kind == "silent":
            s, b = _msg_silent({"hours_since": 31.4, "last_run": "2026-11-28 07:03 ET", "last_status": "success"}, sample=True)
        elif kind == "unreachable":
            s, b = _msg_unreachable(urllib.error.HTTPError("https://x", 401, "Unauthorized", {}, None), sample=True)
        else:
            s, b = _msg_alarm("grocery-ingest-friday-never-started", "ALARM", "Threshold Crossed: 7 datapoints were less than the threshold (1.0).", "", sample=True)
        _notify(s, b)
        return {"ok": True, "sent_sample": kind, "subject": s}

    alarm = _alarm_from_event(event)
    if alarm:
        s, b = _msg_alarm(alarm["name"], alarm["state"], alarm["reason"], alarm["description"])
        _notify(s, b)
        return {"ok": True, "alarm": alarm["name"], "state": alarm["state"], "subject": s}

    # the daily heartbeat check
    sm = boto3.client("secretsmanager")
    secret = json.loads(sm.get_secret_value(SecretId=SECRET_ID)["SecretString"])
    try:
        hb = _query(secret)
    except Exception as e:  # unreachable Snowflake is itself the alert
        s, b = _msg_unreachable(e)
        _notify(s, b)
        return {"ok": False, "error": repr(e)}
    if hb["hours_since"] is None or hb["hours_since"] > MAX_SILENCE_HOURS:
        s, b = _msg_silent(hb)
        _notify(s, b)
        return {"ok": False, **hb}
    return {"ok": True, **hb}
