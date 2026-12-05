"""Speaker-attributed edit distance with one permutation per short audio clip."""
import itertools
import re


def words(text):
    return re.findall(r"[^\W_]+(?:'[^\W_]+)?",text.casefold())


def distance(reference, hypothesis):
    row = list(range(len(hypothesis)+1))
    for i,word in enumerate(reference,1):
        next_row = [i]
        for j,other in enumerate(hypothesis,1):
            next_row.append(min(row[j]+1,next_row[-1]+1,row[j-1]+(word!=other)))
        row = next_row
    return row[-1]


def pair_errors(reference, hypothesis):
    return min(sum(distance(words(r), words(h)) for r,h in zip(reference,perm))
               for perm in itertools.permutations(hypothesis))


def baseline_errors(reference, reply):
    # Credit every defensible attribution of ambiguous, overlapped spans. Each span can be
    # assigned only once; an unrecognized second voice remains a deletion.
    turns = reply.get("speakerTurns", [])
    if not turns:
        return pair_errors(reference, [reply["text"],""])
    slots = sorted({slot for turn in turns for slot in turn["speakers"]})
    if len(slots) > 2:
        # Collapse extra slots optimistically onto the best of the two actual speakers.
        slot_maps = itertools.product((0,1),repeat=len(slots))
    else:
        slot_maps = itertools.permutations((0,1),len(slots))
    best = None
    for mapping in slot_maps:
        known = dict(zip(slots,mapping))
        choices = [sorted({known[s] for s in turn["speakers"]}) or [0,1] for turn in turns]
        for assignment in itertools.product(*choices):
            decoded = [" ".join(t["text"] for t,s in zip(turns,assignment) if s==i) for i in (0,1)]
            score = pair_errors(reference,decoded)
            best = score if best is None else min(best,score)
    return best
