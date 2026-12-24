# Phone LLM

Turn a spare iPhone into a small, private LLM server.

An old iPhone has a capable GPU and several gigabytes of memory, and it is probably in a drawer. This app runs Qwen3.5 on it with [llama.cpp](https://github.com/ggml-org/llama.cpp) and serves an OpenAI-compatible API over the USB cable, over [Tailscale](https://tailscale.com), or both. It works with a free Apple ID; no paid developer account is needed.

On an iPhone 13 Pro Max, Qwen3.5-4B (Q4_K_M, 8192-token context) reads about 139 tokens/s and writes about 10 tokens/s. That suits small background jobs: summaries, classification, tagging. See [Benchmarks](#benchmarks).

## How it works

```
USB:        your code ──> Mac 127.0.0.1:8792 ──(iproxy, cable)──> iPhone 127.0.0.1:8080 ──> llama.cpp
Tailscale:  your code ──(tailnet, access token)──> iPhone 100.x.y.z:8080 ──> llama.cpp
```

The app listens on the phone's loopback address, which the cable reaches, and, if you turn it on, on the phone's Tailscale address. It never listens on Wi-Fi or cellular. Prompts are processed on the phone, and the app itself makes no outgoing connections.

A Mac is always needed to build, sign and install the app. After that, a phone on Tailscale can work away from it; see [Using it without the cable](#using-it-without-the-cable).

With the cable, three launchd jobs on the Mac keep it going:

| Job | What it does |
|---|---|
| `local.phone-llm.usb` | forwards the Mac's port 8792 to the phone |
| `local.phone-llm.watchdog` | relaunches the app if it stops answering, checked every 5 minutes |
| `local.phone-llm.deploy` | rebuilds and reinstalls the app every 3 days, because free signing expires after 7 |

## What you need

- An iPhone on iOS 17 or later. The 4B model was tested on a phone with 6 GB of memory (13 Pro Max). The 2B model is there for phones with less, but has not been tested with this version.
- A Mac with full Xcode (built with Xcode 27.2) and [Homebrew](https://brew.sh).
- An Apple ID. A free one is enough.
- A USB cable, and about 6 GB of free disk space on the Mac.

## Setup

### 1. Prepare the Mac

```sh
brew install xcodegen libusbmuxd libimobiledevice
git clone https://github.com/brettkrueger/phone-llm.git ~/phone-llm
cd ~/phone-llm
cp config.env.example config.env
```

Keep the clone out of `~/Documents`, `~/Desktop` and `~/Downloads`: macOS stops launchd jobs from reading those folders.

In Xcode, open **Settings > Accounts** and sign in with your Apple ID. Then select your team, choose **Manage Certificates**, and add an **Apple Development** certificate if none is listed.

### 2. Prepare the iPhone

1. Plug it in, unlock it and tap **Trust** when it asks about this computer.
2. Open Xcode's **Window > Devices and Simulators** once, so the phone shows its developer settings.
3. On the phone, turn on **Settings > Privacy & Security > Developer Mode** and restart when asked.

### 3. Fill in config.env

- `PHONE_LLM_UDID`: run `idevice_id -l` with the phone plugged in, and paste what it prints.
- `PHONE_LLM_BUNDLE_ID`: any app id nobody else has used, such as `com.yourname.phonellm`.
- `PHONE_LLM_MODEL`: `4B` or `2B`.

### 4. Download, start the jobs, install the app

```sh
./phone-llm-setup              # llama.cpp and the model, with checksums verified
./phone-llm-services install   # the three launchd jobs
./phone-llm-deploy             # build, sign, install, launch
```

The first deploy is expected to install the app and then fail to launch it, because the phone doesn't trust your certificate yet. On the phone, open **Settings > General > VPN & Device Management**, tap your Apple ID under **Developer App**, tap **Trust**, and confirm. (This is not the same as **Trust This Computer**, and the phone needs internet for it.) Then run `./phone-llm-deploy` again. It ends with `=== deployed`.

### 5. Try it

```sh
curl http://127.0.0.1:8792/health

curl http://127.0.0.1:8792/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"messages": [{"role": "user", "content": "Name three uses for an old phone."}]}'
```

Leave the phone plugged in, unlocked, with the app on screen. iOS pauses apps in the background. The app stops the screen from locking by itself, but the side button still locks it.

## API

Over USB, point any OpenAI client at `http://127.0.0.1:8792/v1` with any API key. Over Tailscale, use the phone's address, port 8080, and its access token as the API key.

- `GET /health`
- `GET /v1/models`
- `GET /token` returns the access token, over USB only
- `POST /v1/chat/completions` takes `messages`, `max_tokens` (default 512) and `temperature` (default 0.7). Set `"thinking": true` to make the model reason first; the reasoning is removed from the reply, but counts toward `max_tokens`. Allow a few thousand, because the reply is empty if they run out before the answer. The response includes llama.cpp-style `timings`.

Limits: one completion at a time (others queue, and one whose caller has gone still runs to its end), request bodies up to 1 MB, text only, no tool calls. `"stream": true` is accepted, but the whole reply arrives as a single chunk.

## Benchmarks

Measured in December 2026 on an iPhone 13 Pro Max (iOS 27) over USB, with Qwen3.5-4B at Q4_K_M, an 8192-token context, one request at a time and thinking off.

| Speed | |
|---|---|
| Reading the prompt | 139 tokens/s |
| Writing, short prompt | 10.1 tokens/s |
| Writing, after a prompt of about 1,400 tokens | 9.5 tokens/s |
| Wait for the first token of that reply | 10.5 s |

| Accuracy | Score | 95% margin |
|---|---|---|
| [GSM8K](https://huggingface.co/datasets/openai/gsm8k) (grade-school math) | 92% | about ±7 points |
| [IFEval](https://huggingface.co/datasets/google/IFEval) (following instructions exactly) | 85% | about ±7 points |

Accuracy was scored with [lm-evaluation-harness](https://github.com/EleutherAI/lm-evaluation-harness) through the phone's chat API, using its standard prompts and greedy decoding: GSM8K with 5 examples (`flexible-extract`), IFEval with none (prompt-level strict). The harness stops GSM8K replies at 256 tokens, which cut some answers off before the result, so the 12 replies without a final answer line were asked again with room for 1,024. With the standard limit the score was 83%. To keep the run to a few hours, it used only the first 100 questions of each test, so don't compare these scores directly with published ones, which use the full sets.

## Using it without the cable

Tested on an iPhone 13 Pro Max with iOS 27, called from two Macs on the same tailnet. USB keeps working while it is on.

Install the app over USB first (Setup, above). Then:

1. On the phone, install Tailscale from the App Store, sign in and connect.
2. In Tailscale's settings on the phone, turn on **VPN On Demand** so it reconnects by itself ([docs](https://tailscale.com/kb/1291/ios-vpn-on-demand)).
3. In the Tailscale admin console, open **Machines**, find the phone, and choose **Disable key expiry** from its menu. Otherwise it drops off the tailnet when its key expires, after 180 days by default ([docs](https://tailscale.com/docs/features/access-control/key-expiry)).
4. In Phone LLM, turn on **Serve on Tailscale**. The address appears within a few seconds.
5. Tap **Copy token** and move the token to the machine that will call the phone.

```sh
curl http://100.x.y.z:8080/v1/chat/completions \
  -H "Authorization: Bearer $PHONE_LLM_TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"messages": [{"role": "user", "content": "Hello from far away."}]}'
```

Every request over Tailscale needs the token, including `/health`. The phone makes the token and keeps it in its Keychain. **New token** replaces it and stops the old one at once.

Before you leave the phone somewhere, know what can't be done remotely:

- **Relaunching.** The watchdog works over USB only. After a crash or reboot, someone has to unlock the phone and open the app. Keep it on power, turn off automatic iOS updates, and consider [Guided Access](https://support.apple.com/en-us/111795) to keep the app on screen.
- **Signing.** With a free Apple ID the app expires after 7 days and has to come back to the Mac, and iOS may want someone to tap **Trust** again after a lapse. For a phone that lives elsewhere you want the paid [Apple Developer Program](https://developer.apple.com/programs/), whose signing lasts up to a year.

### Sharing a cabled phone through the Mac

If the phone stays on the cable, the Mac can pass it on to your tailnet instead, on the Mac's address, port 8793. This needs the `tailscale` command from Homebrew.

```sh
./phone-llm-services install-tailnet
```

Callers send the phone's access token, as above. `curl http://127.0.0.1:8792/token` on the Mac prints it. This path doesn't need Tailscale on the phone.

## When something breaks

Logs are in `~/Library/Logs/phone-llm-*.log`.

| Symptom | Fix |
|---|---|
| `No Accounts` or `No profiles for ... were found` | Xcode has lost your Apple ID. Sign in again under **Settings > Accounts**, then run `./phone-llm-deploy`. |
| `errSecInternalComponent` while signing | The script can't reach your login Keychain, usually because it was started over SSH. Run it from Terminal in the logged-in session, or start the launchd job: `launchctl kickstart gui/$(id -u)/local.phone-llm.deploy`. |
| `profile has not been explicitly trusted by the user` | On the phone, trust your Apple ID again under **Settings > General > VPN & Device Management**. iOS can ask again after the signature has expired, and it can't be done remotely. Until then, every launch attempt shows an "Untrusted Developer" popup; `launchctl bootout gui/$(id -u)/local.phone-llm.watchdog` stops the watchdog from causing more, and `./phone-llm-services install` brings it back. |
| "Apple Account Sign-In" popup on the phone | It can appear after you sign in to Xcode, if the phone uses the same Apple ID. If that was you, tap **OK**. |
| `no Apple Development certificate` | Add one under **Settings > Accounts > Manage Certificates**. |
| Installed, but `/health` did not answer | Unlock the phone and open the app. |
| `missing or wrong access token` (401) | Copy the token from the app again, and send it as `Authorization: Bearer <token>`. |
| "Waiting for Tailscale" in the app | Open Tailscale on the phone and connect. |
| The app no longer opens | Its signature expired. Run `./phone-llm-deploy`. |
| `phone-llm-deploy` fails after an Xcode update | Open Xcode once to accept the license and install the iOS platform. |

**Known gap:** the 3-day redeploy does not guarantee a fresh 7 days. Xcode has been seen reusing a signing profile that was about to expire, so the app can go unsigned until the next run. A redeploy that falls due while the Mac is asleep is skipped, so keep the Mac awake. An app that is already running keeps running, but it can't be relaunched until a deploy succeeds.

## Updating

```sh
git pull
./phone-llm-setup              # picks up new source files
./phone-llm-services install   # picks up changed jobs; also install-tailnet if you use it
./phone-llm-deploy
```

## Restoring on a new Mac

Everything except `config.env` is in this repo or downloaded by `phone-llm-setup`. Follow Setup from the top. Reuse the same `PHONE_LLM_BUNDLE_ID` with the same Apple ID to replace the app already on the phone.

To remove the jobs from a Mac: `./phone-llm-services uninstall`.

## License

The code here is MIT; see [LICENSE](LICENSE). llama.cpp (MIT) and the [Qwen3.5 GGUF files from Unsloth](https://huggingface.co/unsloth/Qwen3.5-4B-GGUF) (Apache 2.0) are downloaded separately under their own licenses.
