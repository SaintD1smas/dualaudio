# DualAudio

**Play your MacBook's sound from the MacBook and from a Mac mini across the room: over Wi-Fi, at the same moment.**

[Українською](README.uk.md)

<p align="center">
  <img src="docs/how-it-works.gif" width="720" alt="The MacBook sends its sound to the Mac mini over Wi-Fi and holds its own copy back just as long, so both start playing together">
</p>

Sound takes a moment to cross the network. The MacBook holds its own copy back by the same ~0.2 s, so the two Macs play together.

- **One button** in the MacBook's menu bar. The volume keys change both computers.
- **Stays out of the way:** during calls and with headphones on, DualAudio steps aside by itself.
- **Nothing extra:** no speakers, cables or third-party drivers. Two Macs and this folder.

## What it looks like

The app speaks English and Ukrainian: it follows the system language, and Settings has a switch.

| Off | Playing on both |
|:---:|:---:|
| <img src="docs/panel-off.png" width="300" alt="The panel switched off: a Switch on button"> | <img src="docs/panel-on.png" width="300" alt="The panel switched on: MacBook and Mac mini playing, volume"> |

<details>
<summary><b>All settings</b></summary>
<p align="center"><img src="docs/panel-settings.png" width="320" alt="Settings: boost, loudness leveling, delay adjustment, pause during calls"></p>
</details>

## How it connects

- Once, the MacBook connects to the Mac mini over Remote Login and puts a small receiver and a menu bar icon there. Nothing is downloaded on the Mac mini itself.
- After that one button on the MacBook switches it all on. The sound goes over your home Wi-Fi or a cable.

## What you need

- **A MacBook** with macOS 14.2 or later. Tested on a MacBook Air (Apple silicon) with macOS 15.
- **A Mac mini** with macOS 13 or later. Tested on an Apple silicon Mac mini with macOS 26. Its built-in speaker plays; speakers plugged into the Mac mini are not supported yet.
- Both on the same home network you trust (see Security). A guest Wi-Fi usually keeps devices from seeing each other.
- The passwords of both computers.

Mac only: there is no Windows or Linux version.

## Install

### Step 1. On the Mac mini

1. System Settings → General → Sharing → turn on **Remote Login**.
2. Click the ⓘ next to it. It shows a line like `ssh anna@mac-mini.local`. What follows `ssh` is **your Mac mini's address** (here `anna@mac-mini.local`). Note it down.
3. System Settings → Sound → Output: choose the Mac mini's speakers.
4. Stay logged in. After a restart of the Mac mini the sound comes back only once someone has logged in.

### Step 2. On the MacBook: Apple's tools

Open Terminal (⌘ + Space, type "Terminal") and run:

```bash
xcode-select --install
```

Click Install in the window and wait for it to finish. If it says the tools are already installed, go on.

### Step 3. On the MacBook: download and set up

```bash
git clone https://github.com/SaintD1smas/dualaudio.git ~/dualaudio
```

```bash
cd ~/dualaudio
```

Use your own address from step 1 instead of `anna@mac-mini.local`:

```bash
./setup.sh anna@mac-mini.local
```

On the way it asks:

| You see | You do |
|---|---|
| `Are you sure you want to continue connecting` | type `yes` and press Enter |
| `password:` | the password of the **Mac mini** user (nothing shows as you type) |
| a password window about a certificate | your **MacBook** password |
| "codesign wants to use a key" | Always Allow |

It is finished when it prints `Done.` Do not move the `dualaudio` folder: the app runs from it.

### Step 4. First start

1. Open the app:

   ```bash
   open ~/dualaudio/DualAudio.app
   ```

2. An icon appears in the MacBook's menu bar. Click it, then **Switch on**.
3. Allow **System Audio Recording** and, if asked, finding devices on the local network. If the Mac mini's firewall asks about `DualAudioReceiver`, allow it too.
4. Switch DualAudio off and on again so the permissions take effect.
5. In the same panel: **Settings** → **Start at login**.

### Step 5. Check

Play music on the MacBook: both computers should play it, and the volume keys should change both.

If you hear it doubled or echoing, line up the delay: **Settings** → **Adjust the delay**. The MacBook listens to test sounds with its microphone (about 20 seconds, in a quiet room).

## Use

- **MacBook**, the menu bar panel: on/off, level of each computer, delay. The volume keys control both.
- **Mac mini**, the speaker icon in its menu bar: switch the sound off or on right there. Switched off, the Mac mini gets its own output and volume back.
- **Mac mini**, the Sound menu: the MacBook's sound plays there while **"DualAudio Out"** is the chosen output. Choose another (headphones, speakers) and the choice stays; DualAudio is silent on the Mac mini until "DualAudio Out" is chosen again, there or with **Play here** in the icon's menu. Headphones that disconnect bring it back by themselves.
- **Language** (English or Ukrainian) is switched in the panel's settings; the icon on the Mac mini takes the same.
- Terminal: `./dualaudio.sh on`, `off`, `status`.
- After the Mac mini restarts, the sound returns to it by itself once it is logged in (within a minute). After the MacBook restarts, a DualAudio that was on switches on again if start at login is on.
- When the MacBook sleeps or leaves the network, the Mac mini gets its own sound back after half a minute.

## Good to know

- There is a delay of about 0.2 s so that Wi-Fi stalls are not heard. In video the sound is noticeably behind the picture. The **Cable** mode is for a wired Mac mini.
- When the MacBook's sound goes elsewhere (AirPods, headphones, a display), DualAudio steps aside and the Mac mini does not play it.
- During a call (an app using the microphone and the speakers at once) DualAudio steps aside, on either computer: through two speakers with an open microphone the other side would hear an echo. When muting closes the microphone, DualAudio waits up to three minutes while the other side is still heard.
- While the Mac mini takes no part (switched off, another output, out of reach), the MacBook plays directly, with no delay; loudness leveling and boost do not apply then.
- The MacBook's volume keys do not control the Mac mini's own sound (a video in its browser, say): it plays at the speaker's full level, so turn it down in the player.
- While DualAudio plays on both, the sound of a Screen Sharing session is muted on the MacBook: the Mac mini plays it itself, and a second copy a moment later would echo. To hear it on the MacBook, switch DualAudio off on either side. This also silences a Screen Sharing session to any other Mac.
- On battery DualAudio does not keep the MacBook from sleeping; on mains power it does while switched on.
- Apps that detect meetings may report one while music plays: capturing system audio looks like audio input.

## If something is wrong

| What happens | What to check |
|---|---|
| `setup.sh` cannot connect | Remote Login is on, both are on the same network, the address has no `ssh` in front and includes the user name |
| Silence on the Mac mini | "DualAudio Out" is chosen in its Sound menu (or **Play here** in the icon); the icon does not say it is switched off; the firewall lets `DualAudioReceiver` in; switch DualAudio off and on |
| Silence after the Mac mini restarted | Log in on the Mac mini and wait a minute |
| No icon on the Mac mini | Log in there and run `./dualaudio.sh install-mini` on the MacBook |
| The sound is doubled | **Settings** → **Adjust the delay** |

State: `./dualaudio.sh status`. Logs: `~/.dualaudio/sender.log` on the MacBook, `~/.dualaudio-mini/receiver.log` on the Mac mini. `./dualaudio.sh on` run from Terminal needs System Audio Recording allowed for Terminal too.

## Security

- The sound crosses the network **unencrypted** (UDP, port 5004), and the Mac mini plays packets from anyone who can reach it. Use it on a home network you trust, not on public Wi-Fi.
- The SSH key has no passphrase. Whoever can read it on the MacBook can open a shell on the Mac mini.

## Uninstall

1. Turn off start at login in both menus, then run `./dualaudio.sh off`.
2. On the Mac mini: remove the icon, delete `~/Applications/DualAudioSpeaker.app` and `~/.dualaudio-mini`, and delete the line ending in `dualaudio` from `~/.ssh/authorized_keys`.
3. On the MacBook: delete the `dualaudio` folder, `~/.dualaudio` and `~/.ssh/id_dualaudio*`.
4. In Keychain Access delete the certificate and key named "DualAudio Local Signing".

## Development

`./build.sh test` builds and runs the tests.

## License

[MIT](LICENSE)
