# App Review information

Most rejections of media-player apps come from the reviewer not being able to get in, or from
what they see once they are in. This page sets both up.

## 1. The reviewer's account and server (do this first)

The reviewer needs a Plex account that can reach a server **from Apple's network** (remote access).

1. **Make a new Plex account for Apple** at plex.tv, e.g. `orpheum.review@<your domain>`. Not your
   own account: never give Apple access to your personal library.
2. **Make a demo library on your server** with only content you have the right to show:
   - Films: Blender's open movies (Big Buck Bunny, Sintel, Tears of Steel, Spring, Cosmos
     Laundromat; Tears of Steel and others come in 4K, some in HDR) and public-domain films from
     the Internet Archive.
   - A TV show: any public-domain series from the Internet Archive (so Up Next and episodes show).
   - Music: a couple of Creative Commons albums (Free Music Archive), FLAC if you can (lossless).
   - Add a subtitle file to one film, so the reviewer can see subtitles.
   Commercial films or music in front of a reviewer get apps rejected under guideline 5.2.3
   (piracy) even when you own the discs. Use the same library for screenshots.
3. **Share only the demo library** with the review account (Plex: Settings > Manage Library Access).
4. **Remote access:** check Settings > Remote Access on the server is green, from a phone on
   cellular, signed in as the review account, in the Orpheum iPhone app.
5. **Plex Pass:** Plex now asks for a Plex Pass on the server owner's account (or a Remote Watch Pass
   on the viewer's) to stream video remotely. The reviewer is always remote. If the step 4 test
   fails to play video, this is the reason.
6. Keep the server on and reachable until the apps are approved, and for every later update.

## 2. Sign-in information (App Store Connect > App Review)

- **Sign-in required:** Yes
- **User name:** the review account's email
- **Password:** its password

## 3. Notes (paste, with the account filled in)

```
Orpheum is a player for the user's own Plex Media Server (an independent client; not affiliated with Plex, Inc.). It has no account or server of its own.

HOW TO SIGN IN
1. Open Orpheum and choose "Sign in with Plex". A short code and a QR code appear.
2. On any phone or computer, go to plex.tv/link (or scan the QR code), sign in with the demo account below, and enter the code.
3. The app continues by itself. The demo account has one server with a library of public-domain and Creative Commons films, a TV series and music.

Demo account: <email> / <password>

WHAT TO TRY
- Home: Continue Watching, Up Next and genre rows. Play any film; Tears of Steel is 4K.
- Music: switch to Listen (iPhone: the headphones tab; Apple TV: the gear tab at the far left; Mac: View > Listen) and play an album; playback continues in the background.
- Settings > About: privacy policy, terms of use, open-source licences.

NOTES ON PERMISSIONS AND BACKGROUND MODES
- Local network: used to find and stream from Plex servers on the user's home network. Denying it still allows remote servers.
- Background audio (iPhone, Apple TV): music keeps playing when the app is in the background or the screen is locked.
- Sign in with Apple is not offered because Orpheum is a client for the user's existing Plex account (guideline 4.8 exemption). The app does not create accounts.

The app's source code is public: https://github.com/JeremyMColegrove/orpheum
```

## 4. Contact information

Your name, a phone number Apple can call, and your email. Apple uses it only if review is stuck.

## If a rejection comes back

Reply in Resolution Center rather than resubmitting blindly; paste the rejection here and we'll
answer it together. Typical asks for apps like this one, and the answer:

- **5.2.2, third-party service:** Orpheum uses Plex's public sign-in (plex.tv/link) and API, as
  every third-party Plex client does, only with the user's own account and servers.
- **5.2.3, piracy:** the app plays only media from the user's own server; it ships no content and
  no way to find or download media from the internet.
- **2.1, can't sign in or play:** test the review account remotely (step 1.4) and reply with a
  screen recording.

## 2.1 Information Needed (the seven questions)

Apple sends this to new apps it wants to understand before reviewing; nothing is broken. Answer
in Resolution Center **and** paste the same text into App Review Information > Notes (replacing
section 3's notes, which it includes), so later versions don't get the same question. Attach the
recording to the reply.

### The screen recording

On a physical device on the latest OS, signed in with the **review account**, on cellular or away
from the server's network (as the reviewer will be). One continuous take, starting from the Home
Screen:

1. Tap the Orpheum icon (the recording must start with the launch). If already signed in, sign out
   first (Profile > Sign Out) and quit the app.
2. Sign in with Plex: show the code, enter it at plex.tv/link on another device (cut to or show
   that device), and show the app continuing by itself.
3. Home: scroll the rows. Open a film, play it, turn on subtitles, seek, close.
4. A TV series: open a season, play an episode.
5. Listen: play an album, lock the screen, show it playing on the Lock Screen.
6. Downloads, if in the submitted build: download a film, play it.
7. Settings > About: privacy policy, terms, licences.
8. Profile > Sign Out.

iPhone: Control Center > Screen Recording. Apple TV: on the Mac, QuickTime Player > File > New
Movie Recording, choose the Apple TV under the record button's menu. Mac: Shift-Command-5. One
recording on iPhone is what they asked for; adding the Apple TV one avoids a second round.

### Reply (paste, with the account filled in)

```
Thank you. Answers to each point follow; a screen recording on a physical iPhone running the latest iOS is attached.

1. SCREEN RECORDING
Attached. It starts at launch and shows sign-in, browsing, video and music playback, background audio, settings and sign-out.
- Account registration: Orpheum does not create accounts. Users sign in with an existing Plex account through Plex's own link flow (plex.tv/link). Because the app offers no account creation, in-app account deletion does not apply (guideline 5.1.1(v)); Plex accounts are managed and deleted at plex.tv. The app has Sign Out.
- User-generated content: none. There is no posting, chat, comments or sharing between users.
- Paid content: none. The app is free, has no In-App Purchase, and sells or links to nothing.

2. PURPOSE AND AUDIENCE
Orpheum is a player for people who run a Plex Media Server: a home server holding their own movies, TV shows and music. It is an independent client, not affiliated with Plex, Inc. It solves playing that personal library well on Apple devices: original quality with Dolby Vision, HDR and lossless audio, gapless albums, background music, Apple TV Top Shelf and Siri Remote support, and Mac keyboard shortcuts. The audience is existing Plex users with an Apple TV, Mac or iPhone.

3. SETUP AND ACCESS
Demo account: <email> / <password>
1. Open Orpheum and choose "Sign in with Plex". A code and a QR code appear.
2. On any phone or computer, go to plex.tv/link (or scan the QR code), sign in with the demo account, and enter the code.
3. The app continues by itself to Home. The demo account has one server, reachable from the internet, with public-domain and Creative Commons films (Tears of Steel is 4K), a TV series and music.
Then: play any film; open a TV series for its episodes; switch to Listen (iPhone: the headphones tab; Apple TV: the gear tab at the far left; Mac: View > Listen) and play an album, which keeps playing in the background; Settings > About has the privacy policy, terms and licences.
No sample files are needed: the demo server provides the media.

4. EXTERNAL SERVICES
- Plex (plex.tv, Plex, Inc.): sign-in through Plex's public PIN link flow, and the list of the user's servers. This is the same public API every third-party Plex client uses.
- The user's own Plex Media Server: the library, artwork and media streams. Orpheum connects only to servers the signed-in account has access to.
- Apple CloudKit: anonymous error reports to the developer (no account, name, server address or titles; can be turned off in Settings).
No other data providers, analytics, advertising, payment processors or AI services are used.

5. REGIONAL DIFFERENCES
The app works the same in all regions. What a user sees depends only on their own server.

6. REGULATED INDUSTRY / THIRD-PARTY MATERIAL
Orpheum is not in a regulated industry and ships no third-party media. It plays only media on the user's own server; it has no catalogue and no way to find or download media from the internet. The demo library contains only public-domain and Creative Commons content (Blender Foundation open movies, Internet Archive public-domain films, Creative Commons music). The bundled open-source libraries (FFmpeg, mpv and others) are used under their licences, listed in Settings > About.

7. IN-APP PURCHASE
None. Orpheum is free and has no In-App Purchase, subscriptions or ads. Watching away from home may need the server owner to have a Plex Pass, which Plex sells on its own website; the app does not sell it, link to it or promote it.

Local network permission: used to find and stream from Plex servers on the user's home network; denying it still allows remote servers. Background audio: music keeps playing when the app is in the background or the screen is locked. Sign in with Apple is not offered because the app signs in only to the user's existing Plex account and creates no accounts (guideline 4.8).

The app's source code is public: https://github.com/JeremyMColegrove/orpheum
```
