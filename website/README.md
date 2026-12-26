# AetherOS website (local)

A small static landing page for the AetherOS project. It uses plain HTML, CSS, and JavaScript, with the project logo, wallpaper, and Inter font copied into `assets/`.

## Preview

Serve the project site locally in PowerShell:

```powershell
cd "C:\Users\Eveliks\Documents\Codex\2026-10-23\c\outputs\AetherOS"
py -m http.server 8080 --directory website
```

Then visit <http://localhost:8080>. The forum links switch to `http://127.0.0.1:8081` when the site is opened locally.

The forum has its own backend. In a second PowerShell window, start it like this:

```powershell
cd "C:\Users\Eveliks\Documents\Codex\2026-10-23\c\outputs\AetherOS\website\forum"
.\run-local.ps1
```

The forum is at <http://127.0.0.1:8081>. See [the forum setup guide](forum/README.md) for SMTP and Google sign-in configuration.

The page links to the public AetherOS repository and its current pre-release. Publishing the website is not part of this local preview. The forum backend must be hosted separately on a Python-capable service before `forum.aether-os.lol` can offer accounts and discussions.

## Search indexing

The page includes a canonical URL and search/social metadata for `https://aether-os.lol/`. `robots.txt` allows crawling and points crawlers to `sitemap.xml`. If the domain changes, update the canonical URL, structured data, sitemap, and robots sitemap URL together. Search engines cannot index this local preview; upload it to the domain over HTTPS first, then verify the domain in Google Search Console and submit `/sitemap.xml`.
