"""Measure abstention rules for newly assigned words in a paired short-turn trial."""
import argparse
from collections import Counter, defaultdict
from math import hypot
from statistics import median

from quality import align, mapping_for, read, reference, score, tokens


def normalized(vector):
    length = hypot(*vector)
    return [v / length for v in vector]


def union_duration(spans):
    end = total = 0
    for lo, hi in sorted(spans):
        total += max(0, hi - max(end, lo))
        end = max(end, hi)
    return total


def evidence(word, label, intervals, chunks, centers):
    lo, hi = word['startMs'], word['endMs']
    spans = defaultdict(list)
    for interval in intervals:
        left = max(lo, round(1000 * interval['startSeconds']))
        right = min(hi, round(1000 * interval['endSeconds']))
        if left < right:
            spans[interval['speakerID']].append((left, right))
    duration = max(1, hi - lo)
    own = union_duration(spans[label])
    other = max((union_duration(v) for k, v in spans.items() if k != label), default=0)

    midpoint = (lo + hi) / 2000
    margins = []
    for chunk in chunks:
        if chunk['startTimeSeconds'] <= midpoint <= chunk['endTimeSeconds']:
            vector = normalized(chunk['embedding256'])
            similarities = {k: sum(x*y for x, y in zip(center, vector, strict=True))
                            for k, center in centers.items()}
            target = similarities.pop(label)
            margins.append(target - max(similarities.values()))
    return own / duration, (own-other) / duration, median(margins) if margins else None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('baseline', 'candidate', 'control-variant', 'variant', 'reference'):
        parser.add_argument('--' + name, required=True)
    args = parser.parse_args()
    base, candidate = read(args.baseline), read(args.candidate)
    control, variant = read(args.control_variant), read(args.variant)
    if base['words'] != candidate['words'] or control['rawClusterIDsByStableID'] != variant['rawClusterIDsByStableID']:
        raise ValueError('This paired scorer requires identical words and stable cluster identity.')
    for trial in (control, variant):
        intervals = sorted(trial['result']['intervals'], key=lambda i: (i['startSeconds'], i['endSeconds']))
        order = list(dict.fromkeys(i['speakerID'] for i in intervals))
        if order != [f'speaker_{i+1}' for i in range(len(order))]:
            raise ValueError('Replay speaker numbering differs from interval IDs.')
    centers = {e['speakerID']: normalized(e['vector']) for e in variant['result']['embeddings']}
    features = {}
    for i, (old, new) in enumerate(zip(base['effective_labels'], candidate['effective_labels'], strict=True)):
        if old is None and new is not None:
            features[i] = evidence(base['words'][i], new, variant['result']['intervals'],
                                   variant['chunkEmbeddings'], centers)
    refs = reference(args.reference)
    hyp = tokens(base['words'])
    pairs = align(hyp, tokens(refs))
    mapping = mapping_for(base, refs, pairs)
    _, states = score(candidate, refs, pairs, mapping, 'effective')
    cohort = [(hyp[i][1], states[j]) for i, j in pairs if hyp[i][1] in features and states[j] != 'unscoreable']
    print('Aligned newly assigned tokens:', dict(Counter(state for _, state in cohort)))
    print('Gate,threshold,correct retained,wrong retained,whole-run wrong,whole-run unknown')
    for axis, name in enumerate(('coverage', 'timing lead', 'voice margin')):
        thresholds = [0.25, 0.5, 0.75, 0.9, 1] if axis < 2 else [0, 0.1, 0.2, 0.3]
        for threshold in thresholds:
            labels = candidate['effective_labels'].copy()
            for i, values in features.items():
                if values[axis] is None or values[axis] < threshold:
                    labels[i] = None
            kept = Counter(state for i, state in cohort if labels[i] is not None)
            result, _ = score({**candidate, 'effective_labels': labels}, refs, pairs, mapping, 'effective')
            print(name, threshold, kept['correct'], kept['wrong'], result['wrong'], result['unknown'], sep=',')


if __name__ == '__main__':
    main()
