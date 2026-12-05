"""Exact speaker-time integration, with one best channel permutation for the whole meeting."""
from collections import Counter
import itertools


def score(ref,hyp,duration,margin=0):
    changes={}
    def at(t):return changes.setdefault(max(0,min(t,duration)),[])
    edges=[0,duration]
    for group,turns in (("ref",ref),("hyp",hyp)):
        for start,end,speaker in turns:
            at(start).append((group,speaker,1));at(end).append((group,speaker,-1))
            if group=="ref" and margin:
                for boundary in (start,end):
                    at(boundary-margin).append(("skip","collar",1))
                    at(boundary+margin).append(("skip","collar",-1))
    boundaries=sorted(set(edges)|set(changes))
    states={"ref":Counter(),"hyp":Counter(),"skip":Counter()}
    cells=Counter()
    for t,end in zip(boundaries,boundaries[1:]):
        for group,who,count in changes.get(t,[]):states[group][who]+=count
        if states["skip"]["collar"]>0:continue
        keys=tuple(frozenset(s for s,count in states[group].items() if count>0) for group in ("ref","hyp"))
        cells[keys]+=end-t
    ref_ids=sorted({v for _,_,v in ref});hyp_ids=sorted({v for _,_,v in hyp})
    padding=[None]*max(0,len(hyp_ids)-len(ref_ids))
    def correct_with(mapping):
        return sum(seconds*len(r.intersection(mapping[s] for s in h)) for (r,h),seconds in cells.items())
    best=max((dict(zip(hyp_ids,order)) for order in itertools.permutations(ref_ids+padding,len(hyp_ids))),key=correct_with)
    correct=correct_with(best)
    reference=sum(len(r)*s for (r,_),s in cells.items())
    miss=sum(max(0,len(r)-len(h))*s for (r,h),s in cells.items())
    false=sum(max(0,len(h)-len(r))*s for (r,h),s in cells.items())
    confusion=sum(min(len(r),len(h))*s for (r,h),s in cells.items())-correct
    true_overlap=sum(s for (r,h),s in cells.items() if len(r)>1 and len(h)>1)
    gold_overlap=sum(s for (r,_),s in cells.items() if len(r)>1)
    labeled_overlap=sum(s for (_,h),s in cells.items() if len(h)>1)
    return {"referenceVoicedSpeakerSeconds":round(reference,3),"assignedSpeakerMap":best,
            "DERPercent":round(100*(miss+false+confusion)/reference,2),
            "missPercent":round(100*miss/reference,2),"falseAlarmPercent":round(100*false/reference,2),
            "confusionPercent":round(100*confusion/reference,2),"referenceOverlapSeconds":round(gold_overlap,3),
            "labeledOverlapSeconds":round(labeled_overlap,3),"overlapPrecision":round(true_overlap/labeled_overlap,4) if labeled_overlap else 0,
            "overlapRecall":round(true_overlap/gold_overlap,4) if gold_overlap else 0}
