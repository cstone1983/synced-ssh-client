# Data safety form answers

Play Console > Policy > App content > Data safety. Answers for the app as
built, and what changes when Drive sync and Pro ship. The reasoning uses
Google's own definitions (Play Console Help, "Provide information for Google
Play's Data safety section"); it is my reading of them, so check it against
the form's help text as you go.

## The definitions that decide it

- "Collect" means transmitting data from the app off the device.
- Data sent off the device "that is unreadable by you or anyone other than
  the sender and recipient as a result of end-to-end encryption does not
  need to be disclosed", provided no intermediary, including the developer,
  can read it.
- "Sharing" is transferring collected data to a third party; transfers the
  user starts and reasonably expects (a user-initiated action) are excepted.
- Apps that collect nothing still fill in the form and link a privacy policy;
  the answers can say no data is collected or shared.

## Why the answer is "no data collected"

| What leaves the phone | Why it is not "collection" |
|---|---|
| SSH sessions (username, password or key, everything typed) | Sent only to the server the user chose to connect to, end-to-end encrypted by SSH between the app and that server. The developer never receives it. |
| Home VPN (WireGuard) | Carries the app's own connections above to a router the user runs, encrypted between the app and that router. Its keys stay in the user's encrypted vault. No VPN server of the developer or anyone else is involved. |
| Sync records to a self-hosted server | End-to-end encrypted on the device (XChaCha20-Poly1305 with a key only the user's devices hold). The server is the user's own. |
| Device name and platform to a self-hosted server | Sent to a server the user runs, for the user's own device list; never to the developer. |
| Sync through Google Drive | Records, device names and the keyslot are end-to-end encrypted as above and stored in the app's hidden folder in the user's own Drive (scope `drive.appdata`, which sees nothing else). The developer has no server in the path and never receives it. File names hold only random device ids and counters. |
| Google Play purchases (SSH Sync Pro) | Payment details go from the user to Google Play directly; the app never accesses them. The app only checks whether Pro is owned, on the device, and notes it in the user's encrypted vault so the Windows app knows (ciphertext to anyone else). |
| QR scan for adding a device | Decoded on the device with zxing-cpp; nothing is sent. (ML Kit, which reports usage metrics to Google, was removed for this reason.) |
| Windows update check | Windows only; not part of the Android app. |

## Form answers

1. **Does your app collect or share any of the required user data types?** No.
2. That ends the form. The store listing will show "No data collected" and
   "No data shared with third parties".
3. Privacy policy URL: https://cstone1983.github.io/synced-ssh-client/privacy.html

If Play Console insists on the security questions anyway:
- Is all user data encrypted in transit? Yes (SSH, HTTPS, and the
  payloads are end-to-end encrypted besides).
- Do you provide a way for users to request deletion? Yes: everything is
  on the device or in storage the user controls; Settings > Erase this
  device removes it, and the privacy policy says how to remove Drive data.

## Device names on Drive (decided: encrypted)

On the self-hosted server the device list holds each device's name and
platform in plain text, because the server is the user's own machine. On
Google Drive they are sealed with the vault key like every record (decided
Dec 4 2026), so the Drive folder holds nothing but ciphertext and random ids.

## Re-check before each release

Any new library, permission or network call can change these answers. The
permission allowlist in CI catches new permissions; a new SDK needs a look
at its own data disclosure page.
