"""Window render work for the same source PTS range, using positive drawable.presentedTime."""
import gzip
import json
import math
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent


def percentile(values, q):
    return round(sorted(values)[math.ceil(len(values) * q) - 1], 3) if values else None


def sample(events, start, end):
    selected = {r['sequence'] for r in events if r['name'] == 'select' and start <= r['pts'] < end}
    subset = [r for r in events if r['sequence'] in selected]
    submits = defaultdict(list)
    shown = {}
    for r in subset:
        if r['name'] == 'submit':
            submits[r['sequence']].append(r)
        if r['name'] == 'present' and r['time'] > 0:
            n = r['sequence']
            if n not in shown or r['time'] < shown[n]['time']:
                shown[n] = r
    present = sorted(shown.values(), key=lambda r: r['time'])
    # Extrapolate the first submit audio clock to the first confirmed display.
    av = []
    for r in present:
        group = submits[r['sequence']]
        if group and group[0].get('value') is not None:
            s = group[0]
            av.append(abs(s['value'] + r['time'] - s['time'] - r['pts']) * 1000)
    times = [r['time'] for r in present]
    durations = [(b-a)*1000 for a,b in zip(times,times[1:])]
    gpu = [r['value']*1000 for r in subset if r['name'] == 'renderGPU']
    submitted = sum(map(len,submits.values()))
    return dict(selected=len(selected), submitted=submitted, repeatSubmits=submitted-len(submits),
                confirmedDistinct=len(present), renderGPUMs=round(sum(gpu),2),
                enhanceEvents=sum(r['name']=='enhance' for r in subset),
                uniqueFrameIntervalP95=percentile(durations,.95),
                distinctFPS=round((len(times)-1)/(times[-1]-times[0]),2) if len(times)>1 else None,
                audioSamples=len(av), absAVP95=percentile(av,.95))


def main():
    output = {}
    for path in sorted(ROOT.glob('*.json.gz')):
        name = path.name.split('.')[0]
        with gzip.open(path,'rt') as stream:
            events = json.load(stream)
        assert 'overflow 0' in (ROOT/(name+'.log')).read_text()
        if name in ('p23976', 'p47952', 'p5994', 'p60'):
            output[name] = {'seconds1to6':sample(events,1,6),
                            'jobs':sum(r['name']=='job' for r in events),
                            'refills':sum(r['name']=='refill' for r in events)}
        elif 'hold' in name:
            first = next(r for r in events if r['name']=='select' and r['pts']==3.5)
            # Identical fixed interval, even if a later manual resume occurs.
            e = [r for r in events if first['time'] <= r['time'] < first['time']+2]
            output[name] = {'paused2s':sample(e,3.5,3.501)}
        else:
            output[name] = {key:sample(events,lo,hi) for key,lo,hi in
                            [('static',2.5,5),('animated',7.3,10),('gap',6.2,6.8),('combined',2,11)]}
            output[name]['refills'] = sum(r['name']=='refill' for r in events)
            updates = [r for r in events if r['name']=='subtitleUpdate']
            output[name]['subtitleUpdates'] = len(updates)
            output[name]['subtitleClearsAtVideoPTS'] = [round(r['pts'],3) for r in updates if r['value']==0]
    (ROOT/'summary.json').write_text(json.dumps(output,indent=2)+'\n')
    for name,row in output.items():
        print(name,{k:[v['selected'],v['submitted'],v['enhanceEvents'],v['renderGPUMs'],v['distinctFPS'],v['uniqueFrameIntervalP95'],v['absAVP95']] for k,v in row.items() if isinstance(v,dict)})


if __name__ == '__main__':
    main()
