# Development

`Sources/NollaCore` holds everything without a window: the server calls, the local store, sync and message text. `Sources/Nolla` is the app.

## How mail moves

- `Engine` runs one loop per account and does one thing at a time: the user's changes, then new mail, then the first listing. A page of mail can therefore not overwrite a change that was sent after it.
- `message.confirmed` is what the server said. The other columns are that plus the pending rows in `operation`, recomputed by `MailDatabase.refresh`. A refused change is deleted and the old state shows again.
- Only a refusal in Inbox Zero's own form counts as one. Anything else, such as a proxy's page, is tried again with a growing pause, up to twelve times in an hour, and holds back only later changes to the same messages. Then Nolla gives up and says so.
- `keptMessage` holds text the server does not have: written half a second after the last key, when a window closes and when the app quits. It goes when the draft is saved or the message has gone out. What no window shows appears above the list.
- `Change.undo` works out per message what brings it back. The server changes whole conversations for spam and labels, so the steps say again what the other messages were.
- Gmail gives each user 6,000 units a minute, shared by the server and every copy of Nolla. The server reads whole messages, at 60 units each, so `Engine` spends at most 1,500 a minute: about 20 messages. Don't raise that share. Three copies at 1,500 are 4,500 of the 6,000 before the server has sorted anything, and only the rest after a refusal covers what goes over. After a refused read the whole mailbox rests for one minute, then two, up to 15. The user's changes still go out. A plain 500 on a listing does not rest the mailbox, because one bad message could then hold up new mail. The charge made before each request keeps it to two listings a minute.
- Changes come oldest first, a page of ten at a time. When the first page does not reach the end, the engine looks up the 8 newest inbox conversations at once, and then goes on with the rest at the pace above.
- Undo marks a send as cancelled on this Mac first. The engine then tells the server, which also takes a cancel for a message it has not seen.
- Every send carries a delivery time ten seconds ahead. The server holds it, recognises repeats by its id, and delivers it even if the Mac goes to sleep.
- `SearchQuery` runs Gmail's search syntax on the local store. For Gmail the same text also goes to `/api/threads`, because the mail API cannot search by person, date, size or label. An operator only the server knows shows no local guesses.
- `ListRow.fold` makes bundles from the observed list. Codes, starred mail and tabs that are not bundled stay visible.
- Spam and trash are not in Gmail's listing. Opening one of them asks for its 14 newest conversations, at the cost of a search, and at most once in five minutes. A listing cannot say which of that mail is gone either, so after each full listing the engine asks once, by id, about the spam and trash the listing did not cover.
- The app opens with the accounts it knows. Accounts, tabs, labels, addresses and signatures are then read, and tried again after 30 seconds and more until all of it worked. These few requests are outside the engine's share.
- A migration runs before the first window, so keep it short: iOS ends an app that takes long to start. Work through mail afterwards, as `indexAgain` does.
- The server gives signatures and cannot save one. What a mailbox signs with (`SignatureChoice`) is in `account.signatureChoice`, only on this device, and goes with the account and at sign-out.
- `Extras.swift` has the calls outside the mail API, and what goes with them: calendar replies, login codes and the warnings before a send. Invitations are answered with a calendar reply by mail, since the server offers its own answer only to its web app.
- Mail older than five minutes gets no notification of its own. What a check finds after a time away is counted, and `missedMail` tells of it once all of it is here. Mail that a search or an opened conversation brings is not counted, nor is mail from before the listing began. When Gmail no longer knows the position, after a week or more away, the mailbox is listed again and nothing is told.
- A notification keeps the ids of its messages. It goes when none of them is unread in the inbox any more, wherever that happened.
- Lists observe the database, so a write is all it takes to update every window.

## Interface

The look is shared with Mneme and follows Apple's Liquid Glass guidance (Human Interface Guidelines, as of September 2026). `Style.swift` holds the shared parts.

- Glass is for controls and navigation: the toolbar, the sidebar, the open tab and the undo message. Content sits on standard materials: one card per message, corner radius 20.
- Titles are heavy and rounded. Everything else uses the system text styles.
- Colour comes from the content. A person's colour is derived from their address and tints the top of the conversation, which the toolbar picks up. The only tinted control is Send.
- The compose button sits over the list, actions on the conversation over the conversation, and search at the trailing edge.
- `MailAction` lists every action once, with its title, icon, key and menu shortcut. The toolbar, menu bar, context menu, swipes and Keyboard Shortcuts window all read it. Keys that move around are not actions: the window lists those itself, in `ShortcutsView`.
- A list takes a conversation for unread by what of it is in the inbox, as the number beside Inbox does. Opening it still marks all of it as read.
- `MailWebView` asks before it follows a link whose text names another site (`HTML.otherSite`). On the iPhone a long press shows the address. The system's own preview would load the page, so the menu must come from `contextMenuConfigurationFor`. The compiler only warns when that method no longer matches the protocol, and the page is then loaded. Try it with a link to a server of your own after changing it.
- The page notes the text of a link at a click and when its menu opens, and hands it over once (`MailWebView.takeClicked`). Without a text Nolla asks, so an earlier click never answers for a later link. The page script takes functions from the prototype, since a form in mail hands out its field of the same name instead.
- Quick Look opens the address in a file that holds a link (`.webloc`, `.inetloc`) and loads the pictures of an `.xhtml` page. `Preview.canShow` keeps such kinds from the preview. Before another kind is let in, try it with `qlmanage -p` and a link to a server of your own.
- SwiftUI opens another window for a mail link unless a window says that it takes it. That is what `handlesExternalEvents` in `App.swift` is for.
- An empty `Group` never runs its `task`. Views that load what they show start from a stack.
- On the Mac a toolbar `Menu` is missing from the accessibility tree, so toolbars there use a button with a popover.
- On the iPhone, the assistant's cards for mail offer Send only when the server itself runs the tool. Otherwise they open in the editor, since the phone cannot know what another device sent.
- Problems that need the user show above the list. The foot of the sidebar only reports background work.
- Don't use `fixedSize` in a column: the split view measures columns at almost no width, and the window grows to fit.
- `SharedChat.swift` has the rules for one conversation over several mailboxes: what each assistant is told, when its answer counts, which cards repeat each other. `AssistantModel.swift` runs a question through them. The part Nolla adds to a question starts with `[Nolla <turn> <role>]`, and stored chats are put back together from it, so keep that line readable for older chats.
- `Theme.swift` is the only place for schemes and milkiness. Views say `.washed()` for the colour behind a list and `.pane()` for a surface, and take the accent from `.tint`. In the standard scheme, with milkiness in the middle, both add nothing: compare pictures before and after when you change them.
- Under a scheme, one `Wash` lies behind the whole Mac window (`Ground`), and columns stand on it with `.column()`. Give no pane a background of its own. The toolbar is clear there, so scrolling content ends below it: `.belowToolbar()` for the conversation, `topBar` for the list. Measure the contrast of grey text in dark mode when you change the colours or the glass; it is at least 4.5 now.
- SwiftUI's `Glass` has no opacity, so the system's own bars, toolbar buttons, search field and sidebar take only colour. A selected row on the Mac keeps the accent colour of System Settings.
- A new filled button needs `.filledTint()` (`.sheetTint()` for the button Return presses in a sheet), and a new link `.linkButton()`. The accents of the dark schemes are light, and the system puts a white label on some of them.
- Try a theme without touching saved settings: `open dist/Nolla.app --args -themeScheme synthwave -themeMilkiness 0.8`.
- The icon is an Icon Composer file. Edit `Resources/AppIcon.icon`, not a bitmap.

## iPhone

The iPhone app is built from the same sources. `Sources/Nolla/Mac` and `Sources/Nolla/Phone` hold what differs, and `Platform.swift` in each has the same members. `swift build` leaves out `Phone`, `project.yml` leaves out `Mac`.

```bash
xcodegen
xcodebuild -project Nolla.xcodeproj -scheme Nolla -configuration Release -destination generic/platform=iOS -derivedDataPath build/Device DEVELOPMENT_TEAM=<team> build
xcrun devicectl device install app --device <udid> build/Device/Build/Products/Release-iphoneos/Nolla.app
```

- On the Mac the selected conversation is open. On the iPhone `WindowModel.opened` is, because its list clears the selection after every tap.
- The system's blur at the top of an iPhone's list can stay stretched over the rows after a refresh (iOS 27.2), and its refresh sign turns on top of the tabs. So `topBar` ends the list below the bar, where it gets no blur and the system's refresh sign turns under the tabs. The tabs are a scroll view right under the title and have such a blur too, which `topBar` hides. Nothing that scrolls may touch the title: while a screen slides in, it would get the title's height as an inset and can keep it, with its contents out of sight. The title also takes the first scroll view it finds and shows that one's refresh sign itself, so `topBar` begins with an empty one.
- UIKit stops the app when a notification delegate's `async` form finishes off the main thread. Use the completion handlers.
- A card of the assistant has no Send on the iPhone. The server lists it as waiting after another device has sent it.
- New mail comes when the app is opened, unless the server has an Apple push key. That takes `APNS_KEY_ID`, `APNS_PRIVATE_KEY`, `APNS_TEAM_ID` and `APNS_TOPIC=com.narqulie.nolla` in the server's environment, and `APNS_ENVIRONMENT`: `production` for TestFlight, `sandbox` for a development build. The server knows one topic, so Inbox Zero's own app gets no push then. Build with `PHONE_ENTITLEMENTS=Resources/Phone.entitlements`.
- TestFlight: raise `CURRENT_PROJECT_VERSION`, archive, export with the method `app-store-connect` and upload. A build works for 90 days.
- With a push key the server wakes the app when a mailbox changes, and tells by itself of mail to reply to and of login codes. The same mail can then have two notifications. The one with a `messageId` is the server's, and it goes when Nolla has its own (`tidyNotifications`). A login code from the server does not say which message it is from, so there the two stay.
- The share extension (`Sources/Share`) writes what it gets into the app group `group.com.narqulie.nolla` and opens the app with a `nolla-share:` link that carries nothing. `PhoneRoot` looks for it whenever the app comes to the front, and the message deletes the copies once it has read them. A device build needs a profile with that group, which a wildcard profile does not have.
- The actions for Siri and Shortcuts (`Phone/Intents.swift`) are only on the iPhone. Xcode writes down what they are for the system, and `swift build`, which builds the Mac app, does not.

## Spotlight

Triggers put every message that is new, changed or gone into the table `spotlight`, and `Spotlight.swift` works that queue off. Whatever changes what a message shows there must be in the update trigger too. Signing out empties the index.

## Find in a conversation

Every open message is a web process of its own, and an iPhone has no room for many. So `PageReader` reads the messages one after the other in one hidden page, `Finder` counts the hits in what it read, and only the message with the current hit opens. `MailWebView.findScript` does both the reading and the marking, so that the two agree. The marks are CSS highlights, which leave the page as it is. Text in a drawing (SVG) is counted, but WebKit does not mark it.

On the Mac single letters are commands. `Finder.held` keeps what is typed before the field has the cursor.

## Notifications

New mail comes before the server has sorted it, and iOS can put the app to sleep at any time. So `AppModel.notify` first hands the system a notification for 20 seconds later, and `MailService.sort` then asks the server until it knows the rules. The answer replaces that notification or takes it back. The system keeps a waiting notification when another of the same name is shown, so it has to be removed first.

`NotifyChoices.suggested` gives the levels until the user changes them: by kind for Inbox Zero's own rules, by the words in the name for others. The choices are in the settings of the app, not in the database, and go when the user signs out.

## Mail HTML

`TagWalk` goes through mail once and sees every tag a browser would. Use `HTML.filter` to remove something from mail, not a regular expression: one that searches ahead from every tag can be made to run for minutes, and removing text can join its surroundings into a new tag.

## Tests

`swift test` needs no server: `StubServer` answers for one in the engine and composer tests. The full round trip runs against Inbox Zero's own development stack, which has a made-up mailbox:

```bash
# in a checkout of Inbox Zero, with Node 24, PostgreSQL and Redis installed
pnpm install && pnpm local:start --port 3017

# here
NOLLA_TEST_SERVER=http://localhost:3017 NOLLA_TEST_COOKIE_FILE=/tmp/nolla-cookie swift test
```

The test signs in and writes its session to the cookie file. A debug build can then open that mailbox without a browser:

```bash
CONFIG=debug scripts/bundle.sh
NOLLA_SERVER=http://localhost:3017 NOLLA_COOKIE="$(cat /tmp/nolla-cookie)" dist/Nolla.app/Contents/MacOS/Nolla
```

A debug build has a bundle id of its own, `com.narqulie.nolla.debug`, so its settings stay apart from those of the installed app.

A build signed with an Apple Development certificate is not notarized. Put into `/Applications` over the copy from Homebrew, it does not start until you answer macOS, which asks whether to open it. The question can stand behind other windows, and Nolla shows nothing until then.

`scripts/check-server.sh` does all of this by itself for the newest published Inbox Zero, with the `main` branch of this repository. It says `OK:` or `ALERT:`, and nothing is left running. Run it before a server is updated.

The stack does not decode non-English subjects and file names the way Gmail does, so they look garbled there.

## Release

On the Mac that holds the Developer ID certificate: write `docs/releases/vX.Y.Z.md`, set the version in `scripts/bundle.sh` and `project.yml`, commit to `main`, then run `scripts/release.sh X.Y.Z`. It tests, builds, signs, notarizes, tags, publishes the GitHub release and updates the cask in `Narqulie/homebrew-tap`.
