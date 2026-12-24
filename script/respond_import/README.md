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

The inbox starts as an API channel that nobody can answer from. `connect.rb` gives this same inbox the sales WhatsApp number.
Customers are stored by their WhatsApp number and the inbox keeps a single conversation per customer, so new messages
continue the imported thread. The import can still be repeated after that.

It runs in the same service with `TASK=connect` and a `MODE`:

- `check` (default) only reads: token, number, templates, agents, and which apps receive the messages.
- `connect` goes live. If Meta refuses, it goes back to how it was. Safe to repeat. With another `WABA_ID` it moves the connected inbox to that messaging account: a number needs one that the provider you are leaving does not pay for, or Meta refuses every message you send (error 10, subcode 2593181).
- `disconnect` undoes it. Messages received meanwhile stay.

Other apps on the number (Respond.io) are not touched and keep receiving messages. Messages sent from Respond.io only reach
Chatwoot through the import, and messages sent from Chatwoot never reach Respond.io.

| Variable | Use |
| --- | --- |
| `PHONE_NUMBER_ID`, `WABA_ID` | the sales number and its WhatsApp account, from Meta |
| `TOKEN_INBOX_ID` | WhatsApp inbox already in Chatwoot whose token is reused |

Set `TASK` back to `import` afterwards.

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
