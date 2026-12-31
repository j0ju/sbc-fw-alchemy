# Third-party works in bmcli

bmcli itself is GPLv2 (see the headers of its files). These parts come from
others and keep their own licences. Each licence text is shipped next to the
files it covers, so it stays with every copy (the BMC image included).

| what | files | source | licence |
|---|---|---|---|
| Jersey 10 font (40C3 themes: logo, headings) | `www/gui/fonts/jersey-10-latin-400-normal.woff2`, `www/gui/fonts/jersey-10-latin-ext-400-normal.woff2` | <https://github.com/scfried/soft-type-jersey>, as in the 40C3 design package | SIL Open Font License 1.1, Copyright 2023 The Soft Type Project Authors: `www/gui/fonts/Jersey10-OFL.txt` |
| Hack font, Regular and Bold (40C3 themes: text) | `www/gui/fonts/Hack-Regular.woff2`, `www/gui/fonts/Hack-Bold.woff2` | <https://github.com/source-foundry/Hack> (v3.003), as in the 40C3 design package | MIT (Copyright 2018 Source Foundry Authors) and the Bitstream Vera License (Copyright 2003 Bitstream, Inc.; DejaVu changes public domain): `www/gui/fonts/Hack-LICENSE.txt` |
| 40C3 colours (the `40c3` and `40c3-light` themes in `www/gui/app.css`) | `www/gui/app.css` | 40C3 style guide v1.4, <https://events.ccc.de/congress/2026/infos/styleguide/> | CC0 1.0 (public domain) |

Notes:

- The fonts are unmodified copies of the WOFF2 files in the 40C3 design
  package (`40c3-styleguide-full-latest.zip`, `fonts/`). Hack's italic
  styles are left out (the GUI uses none).
- Hack is not under the OFL. Its MIT and Bitstream Vera terms also allow
  redistribution, as long as the notices go with it; the Vera terms forbid
  selling the fonts by themselves.
- Jersey 10's licence file in the design package lacks the copyright line;
  it is taken from the font's own name table and put at the top of
  `Jersey10-OFL.txt`, as the OFL asks.
