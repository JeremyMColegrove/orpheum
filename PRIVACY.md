# Orpheum Privacy Policy

Effective 5 December 2026. This policy covers Orpheum for Apple TV, Mac and iPhone ("the App"), made by Jeremy Colegrove ("the Developer").

## The short version

The App has no analytics, no advertising and no tracking. It talks to Plex and to the media servers you choose. The only thing the Developer receives is an error report when something goes wrong in the App, which you can turn off in Settings › About › Share diagnostics. Reports contain no account details, no server addresses and nothing about what you watch or listen to.

## What the App stores on your device

- Your Plex sign-in token, kept in the device's Keychain.
- A cache of your libraries (titles, artwork, watch state) and of images, so the App opens quickly and search works offline.
- Your settings, such as playback quality, audio and subtitle choices.
- On Apple TV, the items shown on the Top Shelf.
- A list of the last problems the App ran into (Settings › About › Recent Problems).

Signing out removes your token. Deleting the App removes everything it stored.

## Who the App talks to

- Plex (plex.tv), to sign you in with a code you enter at plex.tv/link, to list the servers your account can use, and to read and sync your watch progress and Plex Home users. Plex's own privacy policy applies to that data: https://www.plex.tv/about/privacy-legal/
- The media servers you use, to browse and play your media. They may belong to you or to people who share with you, and their owners can see what you play, as with any Plex app.

- Apple's iCloud, for error reports to the Developer (below), while Share diagnostics is on.

The Developer cannot see your account, your servers, your libraries or what you watch.

## Error reports

Share diagnostics is on unless you turn it off in Settings › About. While it's on and the App runs into a problem (playback fails, a server answers with an error, the App crashes or freezes), it sends the Developer one report, so the problem can be found and fixed. A report contains:

- an error code, what the App was doing, and the error's description;
- the App's version, the system version and the device model (such as "iPhone16,1");
- the App's own log from the last half hour;
- on iPhone and Mac, Apple's technical report of a crash or freeze, if there was one.

Before it is sent, the App removes sign-in tokens, passwords, PINs, email addresses, server names and addresses, IP addresses and folder names from it. Reports do not include your name, your Plex account, your servers or the titles of your media, and are not used to identify you, for advertising or for tracking.

Reports are stored in the Developer's iCloud container at Apple (CloudKit), which only the Developer can read. Sending one needs the device to be signed in to iCloud; Apple stores it with a random identifier for your iCloud account in this App, from which the Developer cannot learn who you are. Nothing is sent while everything works, at most 25 reports a day are sent, and reports are deleted after they are no longer needed to fix a problem, within one year. Turning Share diagnostics off stops reports at once, including any waiting to be sent.

In Settings › About › Recent Problems on iPhone and Mac you can also prepare a diagnostics file and send it yourself, for example with a support request. You see it before sending, and it goes only where you send it.

Separately, if you have chosen to share analytics with app developers in your device's settings, Apple may send the Developer anonymous crash reports and usage statistics. You can turn this off in Settings > Privacy & Security > Analytics & Improvements.

## Children

The App is not directed at children and collects no personal information from anyone. Error reports carry no personal information.

## Changes

If this policy changes, the new version will be published at https://github.com/JeremyMColegrove/orpheum/blob/main/PRIVACY.md and in the App, with a new effective date.

## Contact

Jeremy Colegrove
jeremy.colegrove@icloud.com
https://github.com/JeremyMColegrove/orpheum/issues
