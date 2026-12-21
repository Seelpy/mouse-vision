"""Offline WebEyeTrack encoder experiment. No JPEG, feature or weight export."""
import argparse
import io
import json
import math
from pathlib import Path
import plistlib
import subprocess
import sys


def patch(frame):
    from PIL import Image
    sample = frame['sample'].get('observation')
    if not sample or not frame.get('jpeg'):
        return bytes(128*512*3)
    face = frame['face']
    (x, y), (w, h) = face['box']
    width, height = face['size']
    x0, y0 = max(x, 0)*width, max(y, 0)*height
    x1, y1 = min(1, x+w)*width, min(1, y+h)*height
    left = max(0, math.floor(x0-.32*(x1-x0)))
    top = max(0, height-math.ceil(y1+.32*(y1-y0)))
    mx, my = sample['middle']
    # Approximate the eye band with Vision rather than MediaPipe landmarks.
    angle = -math.radians(sample['angles'][2] or 0)
    scale = sample['spacing']*2.15/512
    a, b = scale*math.cos(angle), scale*math.sin(angle)
    matrix = (a, -b, mx-left-256*a+64*b, b, a, my-top-256*b-64*a)
    with Image.open(io.BytesIO(frame['jpeg'])) as img:
        return img.convert("RGB").transform((512, 128), Image.Transform.AFFINE,
                                           matrix, Image.Resampling.BILINEAR).tobytes()


def encoder(folder):
    import numpy as np
    import torch
    import torch.nn.functional as F
    model = json.loads((folder/'model.json').read_text())
    spec, = model['weightsManifest']
    raw = np.fromfile(folder/spec['paths'][0], dtype='<f4')
    params = {}
    i = 0
    for entry in spec['weights']:
        assert entry['dtype'] == 'float32' and 'quantization' not in entry
        n = math.prod(entry['shape'])
        params[entry['name']] = torch.from_numpy(raw[i:i+n].reshape(entry['shape']))
        i += n
    assert len(raw) == i
    layers = model['modelTopology']['model_config']['config']['layers'][1]['config']['layers']

    @torch.no_grad()
    def infer(batch):
        values = {}
        for layer in layers:
            kind, c = layer['class_name'], layer['config']
            name = c['name']
            if kind == 'InputLayer':
                values[name] = torch.from_numpy(batch).permute(0, 3, 1, 2).float()/255
                continue
            inputs = [values[p[0]] for p in layer['inbound_nodes'][0]]
            x = inputs[0]

            def weight(key):
                return params[name+'/'+key]
            if kind in ('Conv2D', 'DepthwiseConv2D'):
                depth = kind == 'DepthwiseConv2D'
                kernel = weight('depthwise_kernel' if depth else 'kernel')
                kernel = kernel.permute(2, 3, 0, 1) if depth else kernel.permute(3, 2, 0, 1)
                stride = c['strides']
                if c['padding'] == 'same':
                    pad = []
                    for size, k, step in zip(x.shape[-2:], kernel.shape[-2:], stride):
                        n = max(0, (math.ceil(size/step)-1)*step+k-size)
                        pad = [n//2, n-n//2]+pad
                    x = F.pad(x, pad)
                x = F.conv2d(x, kernel, weight('bias'), stride, groups=x.shape[1] if depth else 1)
            elif kind == 'MaxPooling2D':
                x = F.max_pool2d(x, c['pool_size'], c['strides'])
            elif kind == 'Add':
                x = x+inputs[1]
            elif kind == 'BatchNormalization':
                x = F.batch_norm(x, weight('moving_mean'), weight('moving_variance'),
                                 weight('gamma'), weight('beta'), eps=c['epsilon'])
            elif kind == 'Flatten':
                return x.permute(0, 2, 3, 1).flatten(1).numpy()
            elif kind != 'Activation':
                raise ValueError(kind)
            assert c.get('activation', 'linear') in ('linear', 'relu')
            values[name] = F.relu(x) if c.get('activation') == 'relu' else x
        raise ValueError('Missing embedding')
    return infer


def evaluate(files, args):
    import numpy as np
    import torch
    torch.set_num_threads(4)
    infer = encoder(args.model)
    samples, features, pose, usable, clock = [], [], [], [], [0.]
    for path in files:
        frame = plistlib.loads(path.read_bytes())
        if not samples:
            size = np.array(frame['canvas'])
        assert np.array_equal(size, frame['canvas'])
        s = frame['sample']
        if samples:
            prev = samples[-1]
            dt = s['time']-prev['time']
            clock.append(clock[-1]+(dt if prev['stroke'] == s['stroke'] and 0 < dt < .25 else 0))
        samples.append(s)
        o = s.get('observation')
        ok = bool(o and frame.get('jpeg') and min(o['openings']) > .05
                  and max(o['openings']) > .08 and None not in o['angles'])
        usable.append(ok)
        features.append(dict(zip(o['features'][::2], o['features'][1::2]))['Изображение'] if ok else [0]*120)
        pose.append(o['middle']+[o['spacing']]+o['angles']+o['openings'] if ok else [0]*8)
    cur = np.array([s['cursor'] for s in samples])
    if clock[-1] <= 0:
        raise ValueError("No active recording time")
    elapsed = np.array(clock)/clock[-1]
    train = (elapsed < .6) & usable
    val = (elapsed >= .6) & (elapsed < .8) & usable
    dev = (elapsed < .8) & usable
    test = (elapsed >= .8) & usable
    total = sum(elapsed >= .8)
    if min(train.sum(), val.sum(), test.sum()) < 20:
        raise ValueError('Insufficient signal in one of the chronological splits')

    def benchmark(label, design):
        def fit(mask, penalty):
            x = (design-design[mask].mean(0))/np.maximum(design[mask].std(0), .0001)
            x = np.c_[x, np.ones(len(x))]
            weights = np.ones(len(x))
            reg = np.eye(x.shape[1])*mask.sum()*penalty
            reg[-1, -1] = 0
            for _ in range(3):
                a = x[mask].T*weights[mask]
                pred = x@np.linalg.solve(a@x[mask]+reg, a@cur[mask])
                diff = np.abs((pred-cur)*size)
                dist = np.linalg.norm(diff, axis=1)
                weights = np.minimum(1, .08*np.linalg.norm(size)/np.maximum(dist, 1e-8))
            return diff, dist
        lam = min([.001, .01, .1, 1., 5., 20.], key=lambda l: np.median(fit(train, l)[1][val]))
        err, radial = fit(dev, lam)
        hits = (err[test].max(1) <= 12).sum()
        print(label, 'lambda', lam, 'median/p90 pt', np.round(np.percentile(radial[test], [50, 90]), 2),
              '24pt', hits, '/', total, 'available', test.sum(), flush=True)

    benchmark('Vision texture + pose', np.c_[features, pose])
    vectors = []
    cmd = [args.pillow_python, __file__, str(args.recording), str(args.model), '--pipe']
    with subprocess.Popen(cmd, stdout=subprocess.PIPE) as source:
        for i in range(0, len(files), 8):
            count = min(8, len(files)-i)
            buf = source.stdout.read(count*128*512*3)
            batch = np.frombuffer(buf, np.uint8).copy().reshape(count, 128, 512, 3)
            vectors.append(infer(batch))
        if source.wait():
            raise ValueError('Eye patch conversion failed')
    embedding = np.concatenate(vectors).astype(float)
    benchmark('BlazeGaze + pose', np.c_[embedding, pose])
    benchmark('BlazeGaze + Vision texture + pose', np.c_[embedding, features, pose])


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('recording', type=Path)
    parser.add_argument('model', type=Path)
    parser.add_argument('--pillow-python', default=sys.executable)
    parser.add_argument('--pipe', action='store_true', help=argparse.SUPPRESS)
    options = parser.parse_args()
    frames = sorted(options.recording.glob('*.mvframe'))
    if options.pipe:
        if sys.stdout.isatty():
            sys.exit('Binary pipe required')
        for file in frames:
            sys.stdout.buffer.write(patch(plistlib.loads(file.read_bytes())))
    else:
        evaluate(frames, options)
