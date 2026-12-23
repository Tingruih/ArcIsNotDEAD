# Arc Is Not DEAD

English | [繁體中文](arc-sunset/README.zh-TW.md)

Supported Arc version: 1.178.2 (the latest and the last ver :( )
> only for macOS

![](resource/demo.gif)

Arc no longer opens now that it has been discontinued. This script fixes that, and also lets you sign in to your account and keep using Tab Sync until The Browser Company shuts down the servers (requires a `refreshToken`).

## Usage

With a `refreshToken` (tabs sync):

```sh
cp .env.example .env   # put your token after ARC_REFRESH_TOKEN=
./revive.sh setup
```

Without a `refreshToken` (the browser opens, but you are not signed in and there is no Tab Sync):

```sh
./revive.sh local
```

All commands:

```
./revive.sh <command>

  setup     Turn off the shutdown screen and banner, then restore sign-in and sync with the token in .env
  local     Open Arc with a local identity when you have no token; run it only once
  status    Show the current state without changing anything
  backup    Back up Arc data (quit Arc first)
  undo      Restore the shutdown settings and remove the local identity
```

## How to get your refresh token

Requirement: **a device that is still signed in to Arc**

How it works: when Arc's short-lived token expires, Arc uses the `refreshToken` to get a new one. Moving the system clock forward makes Arc send that request early.

1. Start a network capture tool
2. Turn off Wi-Fi
3. Go to Settings → General → Date & Time, turn off automatic time, and move the clock 1–2 hours forward
4. Turn Wi-Fi back on, then open Arc
5. Find this request in the capture tool:

   ```
   POST https://securetoken.googleapis.com/v1/token?key=...
   ```

6. Open its request body and copy the value of `refreshToken` (without the quotes; the `key` in the URL is not the token):

   ![refreshToken in the request body](/resource/tk.png)

7. Put it in `.env`:

   ```sh
   ARC_REFRESH_TOKEN=your refreshToken
   ```

8. Set the date and time back to automatic