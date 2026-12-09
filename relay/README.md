# DIT Monitor relay

The relay is a small Cloudflare Worker between DIT Monitor on your Mac and the DIT Monitor page on your phones. It does two things:

- **Adding a phone by itself.** After you turn on notifications, the phone leaves its address in a mailbox on the relay, and the Mac picks it up. There's no code to copy.
- **Live progress.** The Mac leaves its jobs on the relay every minute while they run, and the phone page reads them.

Notifications themselves never go through the relay: the Mac sends them straight to your phone's push service (Apple's or Google's).

Everything is encrypted before it leaves the Mac or the phone. The phone's address is sealed so only your Mac can open it, and live progress is sealed with a key only your phones have. The relay stores what it is given and can read none of it. A mailbox is deleted once the Mac collects it, or after 10 minutes. Live progress is deleted a day after its last update.

## Do I need my own?

No. DIT Monitor has its own relay built in, and nothing needs setting up. Set up your own only if:

- you'd rather not share DIT Monitor's relay, or
- DIT Monitor's relay keeps reaching its daily limit (see below).

## Limits of DIT Monitor's own relay

It runs on Cloudflare's free plan, which allows 100,000 requests a day, shared by everyone who uses DIT Monitor. The free plan never charges: past the limit it stops until midnight UTC.

How many requests DIT Monitor makes:

| What | Requests |
| --- | --- |
| A Mac with live progress on, while jobs run | about 60 an hour |
| A phone page open on screen | about 120 an hour |
| Adding a phone | one every 2 seconds while Add a Phone is open |

## When the relay isn't working

- **Notifications still arrive.** They don't use the relay.
- **Adding a phone:** the phone says it couldn't reach the relay. Use **Manual pairing** on the phone (tap Copy, send the code to the Mac by AirDrop or Messages), then paste it in **Settings › Phone notifications › Add a Phone** on the Mac.
- **Live progress:** the phone page shows the last update, in orange as "Mac not reachable since…" after 3 minutes.
- **On the Mac:** Settings › Phone notifications › Relay says "Not reachable" and why. After 2 minutes the Mac also shows a notification, once, until the relay works again.

## Set up your own relay

It takes about 10 minutes and costs nothing.

### What you need

- A free Cloudflare account: sign up at [dash.cloudflare.com/sign-up](https://dash.cloudflare.com/sign-up).
- Node.js 18 or later: install the LTS version from [nodejs.org](https://nodejs.org). To check, run `node --version` in Terminal.

### Steps

1. Download DIT Monitor's source: on [github.com/Briantoma/DITMonitor](https://github.com/Briantoma/DITMonitor), choose **Code › Download ZIP**, and unzip it.
2. Open Terminal and go to its `relay` folder, for example:

   ```
   cd ~/Downloads/DITMonitor-main/relay
   ```

3. Sign in to Cloudflare. A browser window opens; choose **Allow**.

   ```
   npx wrangler login
   ```

4. Publish the relay:

   ```
   npx wrangler deploy
   ```

   If it says your account has no workers.dev subdomain, open [Workers & Pages](https://dash.cloudflare.com/?to=/:account/workers-and-pages) in the Cloudflare dashboard once. That creates one. Then run `npx wrangler deploy` again.

5. Copy the address it prints, such as `https://dit-monitor-relay.yourname.workers.dev`.
6. Open it in a browser. It should say **DIT Monitor relay**.
7. On the Mac, paste it in **Settings › Phone notifications › Relay**.

That's all. Phones already added move to your relay with their next notification. New phones get it from the QR code.

### Several Macs

Each Mac can use the same relay: paste the same address on each. A Mac's live progress has its own channel, which only that Mac can write.

### Updating it

When a DIT Monitor release changes the relay, download the source again and run `npx wrangler deploy` in its `relay` folder. The address stays the same.

### Removing it

Clear the Relay field in Settings to go back to DIT Monitor's own relay. Then, in the `relay` folder:

```
npx wrangler delete
```

## For developers

- `src/index.js`: the Worker. Pairing mailboxes (`/pair/<id>`) and live channels (`/live/<id>`) are Durable Objects. Only the phone page (`https://briantoma.github.io`) may call it from a browser.
- `zsh test.sh`: runs the relay on this Mac with `wrangler dev` and checks it.
