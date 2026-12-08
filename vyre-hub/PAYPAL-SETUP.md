# VYRE HUB PayPal setup

PayPal is the selected checkout provider. The storefront currently only records this choice; checkout is not live until the separate VYRE backend is implemented, configured, and tested.

## PayPal app

1. Open the [PayPal Developer Dashboard](https://developer.paypal.com/dashboard/).
2. Create a REST app for VYRE HUB.
3. Start with **Sandbox** credentials and test buyer/seller accounts.
4. Keep the Client ID and Secret private. The Secret must be stored as a Cloudflare Worker secret, never committed to this repository or pasted into chat.
5. After the production domain and webhook endpoint exist, register the webhook for `PAYMENT.CAPTURE.COMPLETED`, `PAYMENT.CAPTURE.PENDING`, and `PAYMENT.CAPTURE.DENIED`. Save the resulting webhook ID as a Worker secret/config value.

## Planned Worker configuration

- `PAYPAL_ENV`: `sandbox` for testing, then `live` after approval.
- `PAYPAL_CLIENT_ID`: PayPal REST app Client ID.
- `PAYPAL_CLIENT_SECRET`: PayPal REST app Secret (Worker secret).
- `PAYPAL_WEBHOOK_ID`: registered webhook ID used for signature verification.
- `APP_ORIGIN`: exact VYRE HUB production origin.
- Product IDs, prices, and currency: server-side configuration only.

## Required payment safety

- Create orders and capture payments from the server using PayPal Orders v2.
- Never trust a browser redirect or client-provided price as proof of payment.
- Verify PayPal webhook signatures with PayPal's verification endpoint.
- Fulfill only after a verified successful capture, and make fulfillment idempotent so retries cannot issue duplicate keys.
- Match the captured amount, currency, and internal order before issuing a key.
- Keep this backend separate from the existing RYU key system.

## Still needed before checkout can go live

- PayPal Sandbox app credentials configured in Cloudflare.
- Production domain / exact callback origin.
- Product prices and currency.
- PayPal webhook registration after the Worker endpoint is deployed.
- End-to-end Sandbox test, then Live credentials and a real low-value test transaction.
