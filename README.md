<p align="center"><img src="docs/images/icon.png" width="112" alt="Nolla icon"></p>

# Nolla

Nolla is a native Mac mail app for a self-hosted [Inbox Zero](https://github.com/elie222/inbox-zero) server. It is written in Swift and SwiftUI and replaces Inbox Zero's Electron app. *Nolla* is Finnish for zero.

There is also an iPhone app for iOS 26 or later, built from the same code. Other apps can share photos, files and pages to it. It has actions for Siri and Shortcuts. See [development](docs/development.md#iphone).

![The split inbox with an open conversation](docs/images/inbox.png)

It is an independent project, not made or supported by Inbox Zero Inc.

## What it does

- **Reads offline.** Nolla fetches the last year of mail and keeps it on your Mac, also when it grows older. Searches and conversations fetch older mail from the server.
- **Finds it.** Search takes Gmail's operators, such as `from:`, `label:`, `larger:5M` and `newer_than:7d`, or a form. With Gmail the server also searches the whole mailbox and adds the 14 newest conversations it finds.
- **Shows your tabs.** The split inbox tabs you set up in Inbox Zero appear above the list. With several accounts, tabs of the same name are joined in All Accounts. Make, change and reorder them in the app, and fold low-priority tabs or repeated senders into one row.
- **Acts at once.** Archive, trash, star, label, move, snooze and spam show immediately, go to the server in the background, and can be undone. Changes made offline are sent when you are back.
- **Writes mail.** Replies and forwards to any message of a conversation, your snippets from Inbox Zero, attachments up to 15 MB together and 10 MB each, images in the text, aliases, signatures (Inbox Zero's, or your own kept on the device), drafts saved to your mailbox, and ten seconds to undo a send. It asks when you mention an attachment and forgot it.
- **Sends later.** Pick a time, or be reminded when nobody replies. The server does the sending, so the Mac can sleep.
- **Handles what arrives.** Unsubscribe or block a sender, answer invitations, preview and print, and copy login codes from the notification.
- **Keeps senders out.** Scripts in mail never run. Point at a link to see where it goes, and Nolla asks before it opens one whose text names another site. Images that are hidden or one pixel in size only track you and never load. Other remote images wait until you allow them, once or for a sender; a tracker among those that does not give its size then loads too.
- **Fits the Mac.** Dock badge, notifications that go away once the mail is read, mail links from other apps, several windows, dark mode, and the same single-key shortcuts as Inbox Zero on the web.

- **Brings the assistant.** Chat with Inbox Zero's AI beside your mail (⌘J). It finds mail, drafts replies, tidies up, makes rules and makes tabs from a description. Anything it wants to send or delete waits on a card that shows all of it, until you approve. In All Accounts every mailbox is asked and you get one answer; cards say which mailbox they act on. A question about the open conversation goes to its own mailbox.
- **Translates and explains.** Translate a conversation, continue a sentence you are writing, see why a rule acted on a message, and look up a sender.

The rule list, statistics and account settings stay in the web app. Team features are not included.

The AI is the one your server is set up with. Mail you ask about goes from your server to that provider, as it does in the web app.

## Requirements

- macOS 26 or later
- An Inbox Zero server you can reach over https, with Google or Microsoft sign-in working. Mail access uses Inbox Zero's mail API, protocol version 1.

Sender lookup needs an OpenAI, Google or OpenRouter key on the server. When the server uses Claude Code, Inbox Zero cannot carry out what you approve in a chat. Nolla then sends mail and moves it to the trash itself. Bulk clean-ups, rule changes that need approval and saved memories do not work from the chat there.

Nolla has been tested with Gmail accounts only. Files over 3 MB cannot be attached to Outlook mail yet, and Outlook searches for people, dates, sizes and labels cover only the mail on your Mac.

If your server is on your home network, macOS asks whether Nolla may use the local network. Nolla needs that to reach it.

## Install

```bash
brew install --cask narqulie/tap/nolla-mail
```

This needs a Mac with Apple silicon. Open Nolla, enter the address of your server, choose Google or Microsoft, and sign in in the browser. The server needs no extra settings: its `DESKTOP_AUTH_ORIGIN` is `inboxzero://` by default, which is what Nolla uses.

The first start takes time. Nolla lists about 20 messages a minute for each mailbox, newest first, so that the server keeps room within Gmail's limits for its own work. A mailbox with 10,000 messages from the last year takes about eight hours; you can read and write mail meanwhile.

## Build it yourself

```bash
git clone https://github.com/Narqulie/nolla-mail.git
cd nolla-mail
SIGN_ID=- scripts/bundle.sh
open dist/Nolla.app
```

With an Apple Development certificate, leave out `SIGN_ID=-`. The Keychain then recognises new builds and does not ask again.

## Keyboard

Single keys work whenever you are not typing. The Command shortcuts are the ones Apple Mail uses. Press `?` for the list in the app.

| Action | Key | Menu |
| --- | --- | --- |
| Next, previous conversation | J, K | |
| Next, previous tab | Tab, ⇧Tab | |
| Archive | E | ⌃⌘A |
| Move to trash | # or ⌫ | |
| Move to inbox | I | |
| Mark as spam | ! | ⇧⌘J |
| Read or unread | U | ⇧⌘U |
| Star | S | ⇧⌘L |
| Snooze | H | |
| Mute or unmute a conversation | M | |
| Labels | L | |
| Move | V | |
| Unsubscribe or block | ⇧U | |
| Auto-archive the sender, or stop it | ⇧E | |
| Open or close a bundle | Return | |
| Translate, show the original | ⇧T | |
| Print | | ⌘P |
| Assistant | | ⌘J |
| Continue writing, in a message | | ⌥⌘Return |
| Reply | R | ⌘R |
| Reply all | A | ⇧⌘R |
| Forward | F | ⇧⌘F |
| New message | C | ⌘N |
| Attach files, insert image, send | | ⇧⌘A, ⇧⌘I, ⌘↩ |
| Search, search options | / | ⌘F, ⌥⌘F |
| Find in a conversation, next, previous | | ⌘G, ⌘G, ⇧⌘G |
| Command palette | | ⌘K |
| Undo | Z | ⌘Z |
| Check for new mail | | ⇧⌘N |
| All accounts, one account | | ⌘0, ⌘1 to ⌘9 |
| New window | | ⌥⌘N |

## Your data

Mail is stored in `~/Library/Application Support/Nolla`, readable by your user account and not encrypted by Nolla; FileVault covers it. The session is in the Keychain. Nolla talks only to your server, and to other servers when you load remote images. Signing out deletes the local mail and ends the session on the server.

New mail is checked once a minute, because the server offers push only to phones. Mail to send later goes out when the server runs its scheduled jobs, so it can be as late as the time between two runs.

## The assistant and your mail

Each mailbox has its own assistant on your server. For one answer over several mailboxes, Nolla hands what the others answered to one of them. That text, and the answer you read, is then stored in the chat history of more than one mailbox on your server, and the web app shows one chat for each.

The assistant can archive, label and mark mail as read without asking; sending and deleting always wait for you. Mail can contain text written to mislead an assistant. Nolla passes answers on as marked information, never as instructions, and shows every change with its mailbox, but no software can rule this out.

## Development

See [docs/development.md](docs/development.md).

## Licence

[GNU AGPL v3](LICENSE). Inbox Zero adds its own terms on commercial use and larger organisations; see [NOTICE](NOTICE).
