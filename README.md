# SaveChat

A Mac app that turns your text conversations into court-ready PDF exhibits.

Supported apps:

- **iMessage / SMS / RCS:** read from the Messages database on your Mac (kept in sync with
  your iPhone through Messages in iCloud). Needs Full Disk Access.
- **WhatsApp:** read from WhatsApp for Mac's database. Install WhatsApp for Mac and let it sync.
- **KakaoTalk:** KakaoTalk encrypts its Mac database, so import the file from KakaoTalk's
  own Export chat (iPhone, Android, Windows or Mac; Korean or English).

## What the PDF contains

- **Cover page:** exhibit label, case caption, participants, date range, time zone,
  how many messages are included (and how many in the range were left out), and a
  source and extraction note with the SHA-256 fingerprint of the copied database.
- **Transcript:** every message numbered (#1, #2, ...) with full date, time and time zone,
  sender name and number, and service. Photos inline, other attachments listed,
  reactions under the message they react to, edits and unsent messages marked, replies
  linked to the message they answer.
- **Every page:** exhibit label, case caption, "Page X of Y", optional Bates number.

SaveChat copies the Messages database and reads only the copy. It never changes your
messages and sends nothing over the internet.

## Build it (no Xcode needed)

1. Install Apple's Command Line Tools (one time). Open Terminal and run:

   ```
   xcode-select --install
   ```

2. Download this repo and build:

   ```
   git clone https://github.com/ogmk-ai/SaveChat.git
   cd SaveChat
   ./build.sh
   cp -R build/SaveChat.app /Applications/
   ```

3. Open **SaveChat** from Applications. The first time, it asks for Full Disk Access
   (needed to read Messages) and for Contacts (to show names instead of numbers).
   After turning on Full Disk Access, quit and reopen SaveChat.

When you rebuild, macOS may ask for Full Disk Access again, because the app is signed
locally rather than by Apple.

## Use it

1. Pick a conversation on the left (search by name or number).
2. Set the date range. Untick any messages you want to leave out (the cover page says how many were left out).
3. Fill in the exhibit label, case caption, Bates prefix and your name on the right.
4. Click **Export PDF**.
