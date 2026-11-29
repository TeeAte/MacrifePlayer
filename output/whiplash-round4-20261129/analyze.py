"""Recompute full-path metrics for the fixed Whiplash interval using the round-one definitions."""
import gzip
import importlib.util
import json
from pathlib import Path

root = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('baseline', root.parent/'whiplash-round1-20261129'/'analyze.py')
baseline = importlib.util.module_from_spec(spec)
spec.loader.exec_module(baseline)

def whole_movie(events):
    submits = {baseline.key(r):r for r in events if r['name']=='submit'}
    selected = {baseline.key(r):r for r in events if r['name']=='select'}
    shown = sorted((r for r in events if r['name']=='present' and r['time']>0),key=lambda r:r['time'])
    first_timed = next(i for i,r in enumerate(shown) if submits[baseline.key(r)].get('value') is not None)
    frames = shown[first_timed:]
    elapsed = frames[-1]['time']-frames[0]['time']
    intervals = [1000*(b['time']-a['time']) for a,b in zip(frames,frames[1:])]
    outputs = [r['pts'] for r in events if r['name']=='outputReady']
    av = []
    for r in frames:
        submit = submits[baseline.key(r)]
        if submit.get('value') is not None:
            av.append(1000*abs(submit['value']+r['time']-submit['time']-r['pts']))
    return dict(firstPTS=frames[0]['pts'],lastPTS=frames[-1]['pts'],timedWallSeconds=round(elapsed,3),
                presentedFPS=round((len(frames)-1)/elapsed,3),confirmed=len(frames),
                presentedNeural=sum(selected[baseline.key(r)]['value']==1 for r in frames),
                callbacksWithoutTime=sum(r['name']=='present' and r['time']<=0 for r in events),
                refills=sum(r['name']=='refill' for r in events), outputBackwards=sum(b<a-1e-7 for a,b in zip(outputs,outputs[1:])),
                outputDuplicates=len(outputs)-len({round(x,6) for x in outputs}),
                frameIntervalsMs=baseline.distribution(intervals),maxIntervalMs=round(max(intervals),3),
                estimatedAbsAVMs=baseline.distribution(av))


def main():
    results = {}
    for path in sorted(root.glob('*.json.gz')):
        name = path.name.removesuffix('.json.gz')
        with gzip.open(path, 'rt') as stream:
            events = json.load(stream)
        log = (root/(name+'.log')).read_text()
        assert 'overflow 0' in log
        m = baseline.trace_metrics(events, 48 if 'x2' in name else 60)
        m.update(baseline.resource_metrics(log))
        outputs = [r['pts'] for r in events if r['name']=='outputReady' and 3-1e-7<=r['pts']<15-1e-7]
        m['backwardsPTS'] = sum(b < a-1e-7 for a,b in zip(outputs,outputs[1:]))
        m['duplicatesPTS'] = len(outputs)-len({round(t,6) for t in outputs})
        jobs = [r for r in events if r['name']=='job' and 3<=r['pts']<15 and 'value' in r]
        if jobs: m['scheduledNeuralTicks'] = sum(int(r['value']) for r in jobs)
        if name.startswith('whole-'):
            m['wholeMovie'] = whole_movie(events)
        if name == 'seek':
            request = next(r for r in events if r['name']=='seek')
            gen = next(r for r in events if r['name']=='seekGeneration' and r['time']>=request['time'])
            target = next(r for r in events if r['name']=='present' and r['generation']==gen['generation'] and r['time']>0)
            m['seekTarget'] = dict(requestPTS=request['pts'],displayPTS=target['pts'],
                                  visibleMs=round(1000*(target['time']-request['time']),2))
        results[name] = m
        print(name,m['sampledPTS'],m['segmentPresentedFPS'],round(sum(m['segmentRefillDurationsMs'])/1000,2),
              m['segmentWorkerRunMs']['p95'],m['segmentAbsAVMs']['p95'],m['peakSampledFootprintMB'],m['backwardsPTS'],m['duplicatesPTS'])
    (root/'summary.json').write_text(json.dumps(results,indent=2)+'\n')

if __name__ == '__main__':
    main()
