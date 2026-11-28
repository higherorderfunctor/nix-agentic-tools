# Manager+ monthly usage

`proxy-accounted-usage` reports estimated monthly USD spend for credentials used
through CPA. Set `MANAGER_URL` and `MANAGER_KEY_FILE` to the management endpoint
and its key file. The Reader loads the key in process.

- **Budget:** `--limit` is a finite positive USD amount. `--reset-day` (1–28)
  and `--time-zone` (IANA name, default `UTC`) set the calendar month. Use
  `--now-ms` to replay at a fixed epoch millisecond.
- **Credential:** Repeat `--auth-index` to include rotated credentials. Without
  pins, `--provider` and `--base-url` must identify exactly one distinct index
  at that exact URL.
- **Labels:** `--pool` and `--account-name` name the capture.

`accountedSpend.cost` retains the full estimate, including spend above budget.
The monthly window reports used and remaining capacity between 0% and 100%. This
is not a vendor-enforced limit.

The Reader refuses stopped collection, missing model rows for billed calls, or
coverage that cannot rule out deleted events or degraded totals. A model with
tokens but zero cost produces an `unpriced-models` count, never model names.
Calls with no tokens may legitimately cost nothing. A priced model row can hide
unpriced traffic merged into the same display model; the result is an estimate.
