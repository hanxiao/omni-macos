# The film series

Ten films of about a minute: a teaser and nine features. Each film's first frame is its thumbnail. On the site at
hanxiao.io/omni/films, on YouTube and in the README. Everything generated is in `../work/series` (not in git).

Words and facts:
- `scripts.py` what is said, a line at a time; `meta.py` titles, descriptions, chapters, tags. Every number is one the paper,
  the README or docs/notes states.

Material (`gem.py` is the Gemini client, its key in `../work/.gemini-key`):
1. `vo.py`, `judge.py`, `prep_vo.py`: narration, the take chosen (`takes.json`), trimmed, with word times.
2. `music.py`, `beats.py`: a score a film, and its beat grid. `clock.py` puts the lines on the beats.
3. `shots.py`: the paper world, a still and then the still in motion. `reel.py`: the reel that film 02 searches.
4. `stage.sh`, `restage.sh`, `takes1-3.sh`: the app itself, one isolated instance over `Tools/readme/demo-home.sh` (public
   material, never a real index), recorded by `../recwin.swift`.
5. `frames.py`: clips and takes as frames. `pics.py`, `pagefocus.py`: photos and pages for the diagrams.

A film (`films/fNN.py`, drawn with `kit.py` and `movie.py`), run with `uv run --with skia-python --with numpy --with pillow python`:

```sh
render.py sheet f04 out.jpg 57,58,59 4 640    # frames for review
mix.py f04                                    # voice, score cut to length by whole bars, paper sounds, -14 LUFS
render.py video f04 draft.mp4 --draft         # 1080p30, ~25 s
review.py f04                                 # a model watches the draft and lists what is wrong
render.py video f04 master.mp4 --jobs 24      # 4K60, ~110 s on the M3 Ultra
publish.py                                    # captions, Tools/site/films.json, YouTube's titles and descriptions
web.sh master.mp4 site.mp4                    # the site's copy
posters.py                                    # the first frames, for the site and the README
```

`10-ane` was cut again on 2026-12-28: the whole Mac's power and energy (bench-v12) on an M3 Ultra and an M4, where the first cut had the
chip's alone, and the paper's present scores. YouTube cannot take a new file for an old video, so a new cut is a new upload with a new id.

After any change of timing: mix, render and `publish.py` again, then `python3 Tools/site/build.py`. `web.sh` makes the site's
copies, 1080p30 at 1 to 1.5 Mbit/s. YouTube ids go into `Tools/site/films.json` (`youtube` per film, `playlist`).
