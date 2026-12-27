# A film: its clock, its scenes in order, the cut into each, and the sounds that go with them.
from clock import Clock
import kit
class Film:
    def __init__(self, key, plate=None):
        self.key, self.num = key, key[:2]; self.C = Clock(key); self.color = kit.ACCENT[self.num]; self.length = self.C.length; self.scenes, self.cuts, self.sounds = [], [], []
    def scene(self, start, cut=None, color=None):
        """Decorator: this scene runs from `start` to the next one's. `cut`: None (hard), left/right/up/down (sheets of paper), or a function."""
        def add(fn):
            self.scenes.append((start, fn))
            if cut: self.cuts.append((start, cut, color or self.color)); self.sound(start - 0.34, "swish", 0.55)
            else:
                if start > 0: pass
            return fn
        return add
    def sound(self, t, name, gain=0.5): self.sounds.append((t, name, gain))
    def draw(self, c, t):
        cur = [s for s in self.scenes if s[0] <= t + 1e-6] or self.scenes[:1]; kit.SCENE["end"] = min([s[0] for s in self.scenes if s[0] > t + 1e-6] or [self.length]); self._push(c, t); cur[-1][1](c, t); c.restore()
        for i, (at, how, col) in enumerate(self.cuts): kit.wipe(c, t, at, col, how, seed=i + int(self.num))
    def _push(self, c, t):
        """A slow push in, from one sheet of paper to the next, so that nothing ever stands quite still."""
        at = [0.0] + [a for a, _, _ in self.cuts] + [self.length]; a = max(x for x in at[:-1] if x <= t + 1e-6); b = min([x for x in at if x > t + 1e-6] or [self.length]); z = 1 + 0.004 * min(7.0, b - a) * (t - a) / max(0.1, b - a)
        c.save(); c.translate(kit.W / 2, kit.H / 2); c.scale(z, z); c.translate(-kit.W / 2, -kit.H / 2)
    def blur(self, t): return 3 if any(abs(t - a) < 0.34 for a, _, _ in self.cuts) else 1
