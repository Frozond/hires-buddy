# HiRes Buddy

Streams a Mac's system audio to Bluetooth headphones in codecs macOS does not offer (LDAC, aptX HD).

## Language

### Quality

**Collapse**:
The link failing to carry the quality being played, seen as a step down by Sony's ABR or as a pacer drop. Further steps within one second belong to the same collapse.
_Avoid_: Stall, drop (those are causes: the sender falling behind, the pacer discarding audio)

**Short block**:
The transport refusing audio for so little time that the sender never falls 75 ms behind. Below 990 kbps Auto forgives it; at 990 it counts.
_Avoid_: Hiccup, glitch

**Ceiling**:
The highest quality Auto may use after a collapse, one step below what was playing when it began.
_Avoid_: Cap, limit

**Hold**:
How long a ceiling lasts; it grows when collapses recur.
_Avoid_: Backoff, timeout

**Retired**:
Said of 990 kbps after repeated collapses there, when each further one brings the longest hold.
_Avoid_: Disabled, banned
