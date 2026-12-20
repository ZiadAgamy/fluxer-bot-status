# fluxer-bot-stats

One script that keeps your Fluxer bot's server count right on **FluxerList** and **FBL**.

Drop it in your bot's folder, run it once, answer three questions, and the count
posts itself every 30 minutes from then on.

```bash
./fluxer-bot-stats.sh
```

That is the whole setup. The same command later changes a key; `./fluxer-bot-stats.sh uninstall`
removes everything.

It needs `bash`, `curl`, and one of `jq`, `python3` or `node` to read JSON.
Nothing to install, nothing to fetch, no dependencies.

## What it does

1. Asks for your bot token, your FluxerList key and your FBL token, with hidden input.
2. Checks each one against that site's API straight away and tells you what came back.
3. Reads your bot's real server count from Fluxer.
4. Posts the count to both lists once, so you see it work.
5. Installs a job that repeats step 3 and 4 every 30 minutes: cron if the machine
   has it, otherwise a systemd user timer. It tells you which one it used.

A list you leave blank is skipped, never treated as an error. Set it up later by
running the script again and pressing Enter through the parts you do not want to
change.

## The three credentials, and where each comes from

**Fluxer bot token.** In Fluxer, open **User Settings** (gear icon) > **Developer** >
**Applications** > your application, and copy the **Bot token**. If it is not shown,
press **Regenerate** first: the old token stops working at that moment, so update
your bot's own `.env` with the new one too. The token looks like
`<application id>.<secret>`; the script takes the bot ID from the part before the dot.

**FluxerList API key.** Open <https://fluxerlist.com/dashboard> > **Developer** >
**API** > **Generate**. It is shown once and starts with `fl_`. The key must belong
to the bot's owner or to a developer listed on the bot. Docs:
<https://docs.fluxerlist.com/sync-server-count>

**FBL API token.** Open `https://fbl.gg/bots/<your-bot-id>/edit/api` > **Generate**.
It is shown once and has no prefix. Docs: <https://fbl.gg/docs/api/v1/bots>

## Check it, and check it again later

```bash
./fluxer-bot-stats.sh status      # what is configured, when it last ran
./fluxer-bot-stats.sh --dry-run   # what it would post, with no keys shown
./fluxer-bot-stats.sh --test      # post once now and show each site's answer
```

A good run looks like this:

```
count=137 fluxerlist=ok fbl=ok
```

`ok` means the site accepted the number. Open your bot's page on the site to see it.
FluxerList only shows a count if sharing is turned on in the bot's edit page.

## Where things live

Everything sits next to the script:

- `.fluxer-bot-stats.env` - your three credentials, mode 600, never printed
- `.fluxer-bot-stats.log` - one line per scheduled run

If the script is inside a git repository, it adds both files to `.gitignore` the
first time it saves them, so they cannot be committed by accident.

## When something goes wrong

| What you see | What it means | What to do |
| --- | --- | --- |
| `FluxerList: failed (401)` | Key is wrong, revoked, or the account is banned | Generate a new key under Developer > API, run the script again |
| `FluxerList: failed (403)` | The key does not own the bot | Use the owner's key, or ask the owner to add you as a listed developer |
| `FluxerList: failed (404)` | No listing for that bot ID | Check the bot ID is the part of the token before the dot |
| `FluxerList: failed (429)` | Over 12 posts an hour, or the monthly cap | Nothing: it never retries, and the next run posts |
| `FBL: failed (401)` | Token wrong or regenerated elsewhere | Generate a new token on the bot's edit page, API tab |
| `FBL: failed (429)` | Over 60 requests a minute | FBL blocks the token for one hour. Leave it alone; do not loop |
| `Fluxer rejected the bot token (401)` | Token was regenerated on Fluxer | Copy the token again and run the script |
| The count is right here but the site shows nothing | The listing is not sharing the count | Turn on server-count sharing in the bot's edit page |

## Adding another bot list

Each list is a slug in `SITE_SLUGS` plus one arm in each of the small `site_*`
functions: `site_label`, `site_field`, `site_base`, `site_auth`, `site_verify`,
`site_post`, `site_hint`. Add the arms and the list is picked up everywhere,
including `--dry-run` and `status`.

## Remove it

```bash
./fluxer-bot-stats.sh uninstall
```

That deletes the scheduled job, the credentials and the log. Then `rm` the script.

## Licence

MIT. See [LICENSE](LICENSE).
