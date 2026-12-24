# Phone LLM

Turn a spare iPhone into a small, private LLM server.

An old iPhone has a capable GPU and several gigabytes of memory, and it is probably in a drawer. This app runs a small language model on it with [llama.cpp](https://github.com/ggml-org/llama.cpp) and serves an OpenAI-compatible API over the USB cable, over [Tailscale](https://tailscale.com), or both. It works with a free Apple ID; no paid developer account is needed.

On an iPhone 13 Pro Max, Qwen3.5-4B (Q4_K_M, 8192-token context) reads about 139 tokens/s and writes about 10 tokens/s. That suits small background jobs: summaries, classification, tagging. See [Benchmarks](#benchmarks).

## How it works

```
USB:        your code ──> Mac 127.0.0.1:8792 ──(iproxy, cable)──> iPhone 127.0.0.1:8080 ──> llama.cpp
Tailscale:  your code ──(tailnet, access token)──> iPhone 100.x.y.z:8080 ──> llama.cpp
```

The app listens on the phone's loopback address, which the cable reaches, and, if you turn it on, on the phone's Tailscale address. It never listens on Wi-Fi or cellular. Prompts are processed on the phone. The app's only outgoing connections are the model downloads you ask for, over Wi-Fi, from Hugging Face or from a link you paste.

A Mac is always needed to build, sign and install the app. After that, a phone on Tailscale can work away from it; see [Using it without the cable](#using-it-without-the-cable).

With the cable, three launchd jobs on the Mac keep it going:

| Job | What it does |
|---|---|
| `local.phone-llm.usb` | forwards the Mac's port 8792 to the phone |
| `local.phone-llm.watchdog` | relaunches the app if it stops answering, checked every 5 minutes |
| `local.phone-llm.deploy` | rebuilds and reinstalls the app every 3 days, because free signing expires after 7 |

## What you need

- An iPhone on iOS 17 or later. Tested only on a phone with 6 GB of memory (13 Pro Max). The app offers smaller models to phones with less, but no such phone has been tried.
- A Mac with full Xcode (built with Xcode 27.2) and [Homebrew](https://brew.sh).
- An Apple ID. A free one is enough.
- A USB cable, about 3 GB of free disk space on the Mac, and up to 4 GB on the phone.
- Wi-Fi on the phone, to download the model.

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

### 4. Start the jobs, install the app

```sh
./phone-llm-setup              # llama.cpp, with its checksum verified
./phone-llm-services install   # the three launchd jobs
./phone-llm-deploy             # build, sign, install, launch
```

The first deploy is expected to install the app and then fail to launch it, because the phone doesn't trust your certificate yet. On the phone, open **Settings > General > VPN & Device Management**, tap your Apple ID under **Developer App**, tap **Trust**, and confirm. (This is not the same as **Trust This Computer**, and the phone needs internet for it.) Then run `./phone-llm-deploy` again. It ends with `=== deployed`.

The app then downloads the best tested model for your phone (0.5 to 2.7 GB) and starts serving it. The screen and `curl http://127.0.0.1:8792/health` show how far it is.

### 5. Try it

```sh
curl http://127.0.0.1:8792/health

curl http://127.0.0.1:8792/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"messages": [{"role": "user", "content": "Name three uses for an old phone."}]}'
```

Leave the phone plugged in, unlocked, with the app on screen. iOS pauses apps in the background. The app stops the screen from locking by itself, but the side button still locks it.

## Choosing a model

Tap **Change model** in the app.

- **Find the best for this phone** goes down the tested list, best first. It skips models that shouldn't fit the phone's memory or free storage, then downloads one, loads it and times it. If that fails, or it writes fewer than 5 tokens/s, the app moves on to the next. A new install does this by itself.
- **The tested list** has the models under [Benchmarks](#benchmarks). Tap one to use it.
- **Another model** takes a link to any single `.gguf` file that this llama.cpp build can run and that has a chat template. These are untested.

The current model keeps answering while another downloads. Downloads carry on where they stopped, and listed models are checked against a SHA-256. Swipe left on a downloaded model to delete it.

The memory check is an estimate. iOS closes an app that uses too much memory without warning, so a model that closes the app twice while loading is not tried again until you choose it yourself.

The listed models have their own licenses, shown in the app. LFM3's restricts commercial use by larger companies; read it before using that model at work.

## Heat

Long jobs make a phone hot, and iOS then slows it down: on the test phone, Qwen3.5 4B dropped from about 10 tokens/s to under 4. The app helps in two ways:

- It blacks out the screen after a minute without a touch. Tap to bring it back.
- While iOS reports serious heat, it leaves 10 seconds between completions, or 30 if the heat is critical, and `/health` includes `"hot": true`. Allow for that in your client's timeout.

Taking the case off and pointing a small fan at the back should help too. Don't use ice packs or a fridge: condensation can damage the phone.

## API

Over USB, point any OpenAI client at `http://127.0.0.1:8792/v1` with any API key. Over Tailscale, use the phone's address, port 8080, and its access token as the API key.

- `GET /health` says `ok` once a model answers. Before that, `status` is `downloading` (with `percent`), `checking`, `loading` or `no model`. While another model is on its way, `next` describes it.
- `GET /v1/models`
- `GET /token` returns the access token, over USB only
- `POST /v1/chat/completions` takes `messages`, `max_tokens` (default 512) and `temperature` (default 0.7). Set `"thinking": true` to make a model that can reason do so first; the reasoning is removed from the reply, but counts toward `max_tokens`. Allow a few thousand, because the reply is empty if they run out before the answer. The response includes llama.cpp-style `timings`.

Limits: one completion at a time (others queue, and one whose caller has gone still runs to its end), request bodies up to 1 MB, text only, no tool calls. `"stream": true` is accepted, but the whole reply arrives as a single chunk.

## Benchmarks

Measured in December 2026 with the listed 4-bit files, an 8192-token context, one request at a time and thinking off. The table is in the order the app tries the models: best average score first.

| Model | Download | Math | Instructions | Reads, tokens/s | Writes, tokens/s |
|---|---|---|---|---|---|
| [Qwen3.5 4B](https://huggingface.co/unsloth/Qwen3.5-4B-GGUF) | 2.7 GB | 92% | 85% | 121 | 8.3 |
| [Granite 4.1 3B](https://huggingface.co/unsloth/granite-4.1-3b-GGUF) | 2.1 GB | 89% | 79% | 172 | 13.2 |
| [Gemma 4 E4B](https://huggingface.co/unsloth/gemma-4-E4B-it-qat-GGUF) | 4.2 GB | 84% | 82% | 209 | 8.0 |
| [MiniCPM5 2B](https://huggingface.co/openbmb/MiniCPM5-2B-GGUF) | 1.6 GB | 77% | 82% | 267 | 19.1 |
| [Gemma 4 E2B](https://huggingface.co/unsloth/gemma-4-E2B-it-qat-GGUF) | 2.6 GB | 73% | 75% | 776 | 20.3 |
| [LFM3 1.7B](https://huggingface.co/LiquidAI/LFM3-1.7B-GGUF) | 1.1 GB | 80% | 67% | 375 | 25.1 |
| [Qwen3.5 2B](https://huggingface.co/unsloth/Qwen3.5-2B-GGUF) | 1.3 GB | 64% | 62% | 364 | 20.9 |
| [Qwen3.5 0.8B](https://huggingface.co/unsloth/Qwen3.5-0.8B-GGUF) | 0.5 GB | 50% | 59% | 759 | 40.9 |

**Speed** is from an iPhone 13 Pro Max (iOS 27) over USB, with a prompt of about 1,340 tokens: the average of two runs per model, each started once iOS reported normal heat. The models ran one after another, so the phone was warm. Fully rested, Qwen3.5 4B reads about 139 tokens/s and writes about 10. A hot phone is much slower; see [Heat](#heat).

**Accuracy** has a margin of up to about ±10 points, so small gaps between models mean little. It was scored with [lm-evaluation-harness](https://github.com/EleutherAI/lm-evaluation-harness) through the app's chat API, using its standard prompts and greedy decoding:

- Math is [GSM8K](https://huggingface.co/datasets/openai/gsm8k), grade-school word problems, with 5 examples (`flexible-extract`). The harness stops these replies at 256 tokens, which cut some answers off before the result, so replies without a final answer line were asked again with room for 1,024. That raised the scores by 0 to 11 points.
- Instructions is [IFEval](https://huggingface.co/datasets/google/IFEval), following instructions exactly, with no examples (prompt-level strict).

Only the first 100 questions of each test were used, so don't compare these scores directly with published ones, which use the full sets. Qwen3.5 4B was scored on the phone. The others were scored on a Mac, with the same model files and the app's own server code.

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

- **Changing the model.** It's done on the phone's screen.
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
| Completions fail with 503, `no model is loaded yet` | The app is still downloading or loading one, or none is chosen. Look at `/health` or the app's screen. |
| Stuck at "Downloading … 0%" | The phone needs Wi-Fi; the app doesn't download over cellular. |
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

Everything except `config.env` is in this repo or downloaded. Follow Setup from the top. Reuse the same `PHONE_LLM_BUNDLE_ID` with the same Apple ID to replace the app already on the phone and keep its models.

To remove the jobs from a Mac: `./phone-llm-services uninstall`.

## License

The code here is MIT; see [LICENSE](LICENSE). llama.cpp (MIT), [swift-jinja](https://github.com/huggingface/swift-jinja) (Apache 2.0) and the models are downloaded separately under their own licenses.
