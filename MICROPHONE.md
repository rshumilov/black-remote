# Optional microphone forwarding

Desktop audio and microphone forwarding serve different directions. Desktop sound goes to the viewer. The optional HAL driver supplies a temporary input on the Mac being controlled.

The driver requires an Apple signing identity. The app, its voice helper and the driver must be built with the same identity. An ad hoc build cannot use this path. The helper's code signature is checked before the driver accepts audio.

## Build and install

1. Set `BLACK_REMOTE_SIGN_ID` to the 40-character SHA-1 fingerprint of your own valid Apple code-signing certificate. Use it when building the apps as well. Keep private keys in Keychain.
2. From the project root, run `./Tools/voice-driver.sh build/BlackRemoteVoice.driver` with a fresh output path.
3. Check the signature using `codesign --verify --deep --strict build/BlackRemoteVoice.driver`. Inspect the signer and CDHash with `codesign -dv --verbose=4 build/BlackRemoteVoice.driver`.
4. On the Mac that will receive microphone input, run `./Tools/install-voice.sh build/BlackRemoteVoice.driver VERIFIED_CDHASH`, replacing the final argument with the matching verified CDHash. For both directions, repeat on the other Mac.

Installation requires administrator approval. It installs a system-wide plug-in under `/Library/Audio/Plug-Ins/HAL` and restarts Core Audio, briefly interrupting audio for all apps. Stop calls and recordings first. The installer refuses to replace an unrelated driver. Microphone permission is also required on the sending Mac.

## Remove

Disconnect and quit Black Remote. Verify that `/Library/Audio/Plug-Ins/HAL/BlackRemoteVoice.driver` is the plug-in you installed. Move only that bundle out of the HAL directory with administrator approval, then restart the Mac when convenient. The main application builds and runs without this plug-in.
