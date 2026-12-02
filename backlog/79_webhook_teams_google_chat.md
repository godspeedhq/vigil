# The webhook backend: Microsoft Teams and Google Chat

The webhook backend (15.3, backlog 78) posts one JSON body: `text`,
`content` and `vigil`. It is tested against a generic JSON receiver; Slack,
Mattermost and Discord read `text` or `content` and are expected to work,
not yet tested against the real services. Two common receivers are not
supported yet (user, 2026-12-02):

- **Microsoft Teams.** The Office 365 "Incoming Webhook" connectors are being
  retired. Their replacement, Workflows, expects an Adaptive Card
  (`{"type":"message","attachments":[{"contentType":
  "application/vnd.microsoft.card.adaptive","content":{...}}]}`), so the
  ready-made "post to a channel" workflow does not show Vigil's body. A
  workflow with its own HTTP trigger could read `text`; untested.
- **Google Chat.** Google's APIs usually refuse unknown fields, and the body
  has `content` and `vigil`: the post is likely refused with HTTP 400, which
  Vigil drops and counts with `reason=rejected`, so nothing arrives.

## To decide

- One optional key on a webhook, for example `format = teams` or
  `format = google_chat`, sending the same sentence in the body that
  receiver expects; the default body unchanged. Or documented receiver-side
  setups only.

## Done when

Each supported receiver is tested against the real service, with a capture
as evidence, on Linux, macOS and Windows; the README's "Which receivers
work" table and specification 15.3 say so. Slack, Mattermost and Discord are
tested against the real services too, or stay marked untested.
