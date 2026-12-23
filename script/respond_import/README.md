# Respond.io → Chatwoot import

Copies WhatsApp contacts and conversations (messages, comments, calls, files) from Respond.io into Chatwoot. It only reads
from Respond.io. Other channels are left out, and so are contacts with neither a phone nor WhatsApp messages.

It is safe to run again at any time:

- New contacts and messages are added. Existing ones are recognised by their Respond.io id, so nothing is duplicated.
- A contact field is updated only if it is empty or still holds what the last import wrote. Edits made in Chatwoot stay.
- Nothing is deleted.
- Messages keep their WhatsApp id, so one Chatwoot already received live is not added twice.
- Files that failed to download are tried again.

Everything goes to one inbox, `Ventas WhatsApp`: one resolved conversation per customer, with the original dates. No
webhooks, notifications, emails or automations fire.

## Going live

The inbox starts as an API channel that nobody can answer from. When the sales number is connected, give this same inbox
the WhatsApp channel instead of creating another inbox. Customers are stored by their WhatsApp number and the inbox keeps
a single conversation per customer, so new messages continue the imported thread. The import can still be repeated after that.

## Run on Railway

Service `respond-import` in the `chatwoot` project: this repo, `Dockerfile.respond_import`, restart policy "never",
same variables as `web` plus `RESPOND_TOKEN`. Each deployment is one run; the logs end with the totals and any failures.

| Variable | Use |
| --- | --- |
| `RESPOND_TOKEN` | Respond.io API token |
| `CHATWOOT_ACCOUNT_ID` | default `1` |
| `LIMIT` | only the first N contacts, to try it out |
| `CONTACT_IDS` | only these Respond.io contacts, comma separated |
| `USER_ALIASES` | `respond@mail=chatwoot@mail,…` for agents with a different email in Chatwoot |
| `WORKERS` / `RESPOND_RATE` | default `4` / `4` requests per second (Respond.io allows 5) |
| `SKIP_MEDIA` | `1` to leave files for a later run |

`RAILS_MAX_THREADS` must be at least `WORKERS` + 1.
