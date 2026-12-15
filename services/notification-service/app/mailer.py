"""SMTP delivery. In docker-compose this points at MailHog so every email can be inspected in a browser."""
import logging
import smtplib
from email.message import EmailMessage

from . import config

log = logging.getLogger("mailer")


def send(to: str, subject: str, body: str) -> None:
    msg = EmailMessage()
    msg["From"] = config.MAIL_FROM
    msg["To"] = to
    msg["Subject"] = f"[{config.CLINIC_NAME}] {subject}"
    msg.set_content(f"{body}\n\n--\n{config.CLINIC_NAME}\nThis is an automated message, please do not reply.")
    box = "font-family:Arial,sans-serif;max-width:560px;margin:auto;border:1px solid #e5e7eb;border-radius:8px;overflow:hidden"
    msg.add_alternative(
        f"""<div style="{box}">
  <div style="background:#0f766e;color:#fff;padding:16px 20px;font-size:18px;font-weight:bold">{config.CLINIC_NAME}</div>
  <div style="padding:20px;color:#111827;line-height:1.5">
    <h2 style="margin-top:0;font-size:18px">{subject}</h2>
    <p>{body.replace(chr(10), '<br>')}</p>
  </div>
  <div style="padding:12px 20px;background:#f9fafb;color:#6b7280;font-size:12px">Automated message. Please do not reply.</div>
</div>""",
        subtype="html",
    )
    with smtplib.SMTP(config.SMTP_HOST, config.SMTP_PORT, timeout=10) as smtp:
        smtp.send_message(msg)
    log.info("email sent to %s: %s", to, subject)
