"""Storage-buffer reads the translator split into words, read whole again (wide_loads, a step of dmsh_build.py).

Ampere reads a storage buffer 64 or 128 bits at a time (LDG.E.64 / .128); the translator splits each into 32-bit LoadGlobal operations, and spirv-cross writes
every word with an address of its own:

    int _3487 = _3483 + 32;  uint _3499 = uint(int(uint(_3487) >> uint(2)));  float _3501 = as_type<float>((*spvDescriptorSet0.fp_s3)._m0[int(_3499)]);
    int _3503 = _3487 + 4;   uint _3505 = uint(int(uint(_3503) >> uint(2)));  float _3507 = as_type<float>((*spvDescriptorSet0.fp_s3)._m0[int(_3505)]);

Metal's front end cannot tell that such words are neighbours (each index is the shift of its own sum, then widened), so they stay separate loads, each with its
own address arithmetic. Splatoon Raiders' material shader (Hoian_UBER) reads its lights this way, 80 bytes a light in a loop over the lights, about 240 words in
all: on an M1 the scene's lit pass took 70 ms, 16 ms with the words read as below (median GPU time of the pass, the opening dialogue scene).

Here the words of one read-only buffer (const device) at byte offsets k, k+4, ... from one value, with no brace between them (one block of straight-line code),
become one read of a packed_uint2/3/4 at the first of them, and each word reads its lane. A packed vector needs only 4-byte alignment, so it may sit wherever
the words could; the shader does not write the buffer through its own binding, and a run ends at any line that may write memory or change a value (a store
through a subscript or a pointer, an atomic, a barrier, an image write, an assignment to an existing variable), so a write through another binding to the
same memory, or a common value that changes, cannot fall between its words: reading the later words earlier gives the same values. A run starts on a 16-byte
step of the common value and holds at most four words, as the original wide reads did; a run whose lowest word is not read first is left alone.

A buffer whose address came from a game uniform slot or the push constants is bounded (the translator's TranslationFlags.MetalStorageBounds, GitHub issue #2618): each
word is read only inside the memory the host bound, from its length table (c[DMSH_SBLEN_BANK], dmsh_abi.h), and gives 0 outside it:

    int _96 = int(_49);  bool _100 = (uint(_96) + (*spvDescriptorSet0.cp_c27)._m0[0].x) < (*spvDescriptorSet0.cp_c27)._m0[0].y;
    float _51 = as_type<float>(select(0u, (*spvDescriptorSet0.cp_s0)._m0[_100 ? _96 : 0], _100));   (as dmsh_rewrite.select_guards writes it)

A run of such words is read whole when its first and its last word are both inside (the bound is one interval of word indices), and word by word, each bounded as
before, when it is not (a run that crosses the end of the memory bound): the same words, the same zeros, and one read in the usual case.
"""
from collections import Counter, defaultdict
import re

import dmsh_abi as abi

_IDENT = r'_[0-9A-Za-z_]+'
_BUF = r'[a-z]p_s\d+'   # storage buffer bindings: vp_ / fp_ / cp_ / gp_ ... s<n>
_ADD = re.compile(r'^\s*int (' + _IDENT + r') = (' + _IDENT + r') \+ (-?\d+);\s*$')
_IDX = re.compile(r'^\s*uint (' + _IDENT + r') = uint\(int\(uint\((' + _IDENT + r')\) >> uint\(2\)\)\);\s*$')
_LOAD = re.compile(r'\(\*spvDescriptorSet0\.(' + _BUF + r')\)\._m0\[(?:int\((' + _IDENT + r')\)|(\d+))\]')
_RO = re.compile(r'^\s*const device ' + _IDENT + r'\* (' + _BUF + r') \[\[id\(\d+\)\]\];', re.M)
_OP = r'(?:[-+*/%|&^]|<<|>>)?=(?!=)'
_WRITE = re.compile(r'atomic_|_barrier\(|\.write\(|\]\s*' + _OP + r'|^\s*\*|^\s*' + _IDENT + r'\s*' + _OP)   # lines a run does not reach across
_VEC = {2: 'packed_uint2', 3: 'packed_uint3', 4: 'packed_uint4'}
_SIGNED = re.compile(r'^\s*int (' + _IDENT + r') = int\((' + _IDENT + r')\);\s*$')   # a bounded read's signed copy of its word index
_TABLE = r'\(\*spvDescriptorSet0\.[a-z]+_c%d\)\._m0\[\d+\]\.[xyzw]' % abi.SBLEN_BANK   # a word of the length table
_INSIDE = re.compile(r'^\s*bool (' + _IDENT + r') = \((?:uint\((' + _IDENT + r'|\d+)\)|(\d+)u) \+ (' + _TABLE + r')\) < (' + _TABLE + r');\s*$')
_BLOAD_SEL = re.compile(
    r'select\(0u, \(\*spvDescriptorSet0\.(' + _BUF + r')\)\._m0\['
    r'(?:(' + _IDENT + r') \? (' + _IDENT + r'|\d+) : 0|int\((' + _IDENT + r')\)|(0))'
    r'\], (' + _IDENT + r')\)'
)
_BLOAD_TERN = re.compile(
    r'(?<![\w.])(' + _IDENT + r') \? \(\*spvDescriptorSet0\.(' + _BUF + r')\)\._m0\['
    r'(?:\1 \? (' + _IDENT + r'|\d+) : 0|int\(\1\)|(0))'
    r'\] : 0u(?![\w.])'
)
_SPARSE_DIRECT = (
    r'(?:'
    r'select\(0u, \(\*spvDescriptorSet0\.(?P<buf1>' + _BUF + r')\)\._m0\[(?:' + _IDENT + r' \? (?:' + _IDENT + r'|\d+) : 0|int\(' + _IDENT + r'\)|0)\], (?P<in1>' + _IDENT + r')\)'
    r'|'
    r'(?P<in2>' + _IDENT + r') \? \(\*spvDescriptorSet0\.(?P<buf2>' + _BUF + r')\)\._m0\[(?:(?P=in2) \? (?:' + _IDENT + r'|\d+) : 0|int\((?P=in2)\)|0)\] : 0u'
    r')'
)
_SPARSE_READ = re.compile(
    r'(?m)^(?P<lookup>(?P<indent> *)ulong (?P<addr>_\d+) = dmsh_sparse_storage_address\([^;\n]+\);\n)'
    r'(?P=indent)uint (?P<value>_\d+);\n'
    r'(?P=indent)if \((?P=addr) != 0ul\)\s*\{\s*(?P=value) = \*\(reinterpret_cast<(?:const )?device uint\*>\((?P=addr)\)\);\s*\}\s*else\s*\{\s*'
    r'(?P=value) = (?P<direct>' + _SPARSE_DIRECT + r');\s*\}'
)
_SPARSE_WORD = ('#ifndef DM_SPARSE_WORD\n#define DM_SPARSE_WORD\n'
                'static inline __attribute__((always_inline)) uint dmsh_sparse_word(ulong address, uint direct)\n'
                '{ return address ? *reinterpret_cast<const device uint*>(address) : direct; }\n#endif\n')


def _find_bloads(ln):
    found = []
    for m in _BLOAD_SEL.finditer(ln):
        buf, in1, idx, in_int, zero, in_tail = m.groups()
        if in1 is not None and in1 != in_tail: continue
        if in_int is not None and in_int != in_tail: continue
        idx_val = '1' if in_int is not None else ('0' if zero is not None else idx)
        found.append((m, buf, in_tail, idx_val))
    for m in _BLOAD_TERN.finditer(ln):
        cond, buf, idx, zero = m.groups()
        idx_val = '0' if zero is not None else ('1' if idx is None else idx)
        found.append((m, buf, cond, idx_val))
    return found


def _root(v, adds):   # (value, byte offset) the sums lead back to
    off = 0
    for _ in range(64):
        if v not in adds: break
        v, k = adds[v]; off += k
    return v, off


def wide_loads(msl):
    if 'spvDescriptorSet0.' not in msl or '._m0[' not in msl: return msl
    ro = set(_RO.findall(msl))
    if not ro: return msl
    original = msl
    if 'dmsh_sparse_storage_address' in msl:
        # Keep the contiguous reads visible to packed-load formation. Every lane still evaluates its own sparse page address.
        def compact(m):
            buf = m['buf1'] or m['buf2']
            if buf not in ro: return m[0]
            return f"{m['lookup']}{m['indent']}uint {m['value']} = dmsh_sparse_word({m['addr']}, {m['direct']});"
        compacted = _SPARSE_READ.sub(compact, msl)
        if compacted != msl:
            msl = compacted if '#define DM_SPARSE_WORD' in compacted else compacted.replace('using namespace metal;\n', 'using namespace metal;\n' + _SPARSE_WORD, 1)
    lines = msl.split('\n')
    adds, idx, signed, inside = {}, {}, {}, {}
    for ln in lines:
        m = _ADD.match(ln)
        if m: adds[m.group(1)] = (m.group(2), int(m.group(3))); continue
        m = _IDX.match(ln)
        if m: idx[m.group(1)] = m.group(2); continue
        m = _SIGNED.match(ln)
        if m: signed[m.group(1)] = m.group(2); continue
        m = _INSIDE.match(ln)
        if m: inside[m.group(1)] = (m.group(2) or m.group(3), m.group(4), m.group(5))   # (signed index or const str, words before, words in all)
    words, block = {}, 0   # (block, buffer, value, bound) → {byte offset: (line, match, bounded read's (signed index or const, before, total) or None)}
    for i, ln in enumerate(lines):
        if '{' in ln or '}' in ln or _WRITE.search(ln): block += 1; continue
        bs = _find_bloads(ln)
        ms = [m for m in _LOAD.finditer(ln) if not any(b[0].start() <= m.start() and m.end() <= b[0].end() for b in bs)]
        if len(ms) + len(bs) != 1: continue
        if ms:
            m = ms[0]
            if m.group(1) not in ro or ln[:m.start()].rstrip().endswith('&'): continue
            if m.group(3) is not None:
                v, off, bound = None, int(m.group(3)) * 4, None
            elif m.group(2) in idx:
                v, off = _root(idx[m.group(2)], adds)
                bound = None
            else:
                continue
            buf_name = m.group(1)
        else:
            m, buf_name, cond, idx_val = bs[0]
            bound = inside.get(cond)
            if buf_name not in ro or not bound or bound[0] != idx_val: continue
            if idx_val.isdigit():
                v, off = None, int(idx_val) * 4
            elif signed.get(idx_val) in idx:
                v, off = _root(idx[signed[idx_val]], adds)
            else:
                continue
        if off % 4 == 0: words.setdefault((block, buf_name, v, bound[1:] if bound else None), {}).setdefault(off, (i, m, bound))
    edits, n = {}, 0
    for (_, buf, v, _), by_off in words.items():
        for base in sorted({off - off % 16 for off in by_off}):
            run = []
            while len(run) < 4 and base + 4 * len(run) in by_off: run.append(by_off[base + 4 * len(run)])
            if len(run) < 2 or any(i < run[0][0] for i, _, _ in run): continue
            name, vec = f'_dmw{n}', _VEC[len(run)]; n += 1
            src = f'(*spvDescriptorSet0.{buf})._m0'
            if run[0][2] is None:
                at_expr = str(base // 4) if v is None else f'int({run[0][1].group(2)})'
                decl = f'{vec} {name} = *(const device {vec}*)&{src}[{at_expr}];'
            else:   # bounded: whole when its first and last words are inside, else each word as the translator bounds it
                first, before, total = run[0][2]
                if v is None:
                    base_w = base // 4
                    ins = [f'(uint({base_w + k}) + {before}) < {total}' for k in range(len(run))]
                    lanes = ', '.join(f'select(0u, {src}[{ins[k]} ? {base_w + k} : 0], {ins[k]})' for k in range(len(run)))
                else:
                    ins = [f'(uint({first} + {k}) + {before}) < {total}' for k in range(len(run))]
                    lanes = ', '.join(f'select(0u, {src}[{ins[k]} ? {first} + {k} : 0], {ins[k]})' for k in range(len(run)))
                at_expr = str(base // 4) if v is None else first
                decl = (f'bool {name}_in = {ins[0]} && {ins[-1]};\n'
                        f'{vec} {name} = {name}_in ? *(const device {vec}*)&{src}[{at_expr}] : {vec}({lanes});')
            for w, (i, m, _) in enumerate(run): edits.setdefault(i, []).append((m.start(), m.end(), f'{name}.{"xyzw"[w]}', decl if w == 0 else None))
    if not edits: return original
    for i, es in edits.items():
        ln, pre = lines[i], []
        for s, e, rep, decl in sorted(es, reverse=True):
            ln = ln[:s] + rep + ln[e:]
            if decl: pre.append(decl)
        indent = lines[i][:len(lines[i]) - len(lines[i].lstrip())]
        lines[i] = ''.join(indent + d.replace('\n', '\n' + indent) + '\n' for d in pre) + ln
    return '\n'.join(lines)


# Metal can keep reads at uniform addresses in constant registers (PR #2889). The argument ID and the host's binding stay the same.
# Count every mention of each buffer. Only direct word reads and the packed loads emitted by wide_loads can follow a promotion.
_RO_DECL = re.compile(r'^\s*(const device) ' + _IDENT + r'\* (' + _BUF + r') \[\[id\(\d+\)\]\];', re.M)
_STORAGE_NAME = re.compile(r'\b' + _BUF + r'\b')
_WORD_READ = re.compile(r'(?:\*\((?P<cast>const device) packed_uint[234]\*\)(?=&\(\*))?'
                        r'(?P<address>&\s*(?:\(\s*)*)?\(\*spvDescriptorSet0\.(?P<buf>' + _BUF + r')\)\._m0\[')
_DEVICE_REFERENCE = re.compile(r'\bdevice\s+([^;{}()&]*)&')


def _has_elem_device_ref(msl):
    """True if msl declares a device reference parameter that could bind an array element (_m0[i]) without '&'."""
    for m in _DEVICE_REFERENCE.finditer(msl):
        # Ignore loop watchdog (dm_loop_state&), BufferBlock struct refs (_NN&), and spvUnsafeArray::operator[] (device T& operator []).
        body = m.group(1).strip()
        if body == 'dm_loop_state' or re.fullmatch(r'_\d+', body): continue
        if body == 'T' and re.match(r'\s*operator\s*\[', msl[m.end():m.end() + 16]): continue
        return True
    return False


def constant_reads(msl, read_only, mode='fp'):
    """Promote translator-confirmed read-only slots with no escaping pointer or reference."""
    if mode in ('0', 'off', '') or not read_only or not _RO.search(msl): return msl
    # A helper taking a device element reference can borrow an array element without an address-of operator.
    if _has_elem_device_ref(msl): return msl
    stages = {stage.strip() for stage in mode.split(',')}
    mentions = Counter(_STORAGE_NAME.findall(msl))
    reads = defaultdict(list)
    for access in _WORD_READ.finditer(msl):
        reads[access['buf']].append(access)
    edits = []
    for decl in _RO_DECL.finditer(msl):
        buf = decl[2]
        if int(buf[4:]) not in read_only or (mode != 'all' and buf[:2] not in stages): continue
        accesses = reads[buf]
        if not accesses or len(accesses) + 1 != mentions[buf]: continue
        if any(access['address'] and not access['cast'] for access in accesses): continue
        edits.append(decl.span(1))
        edits.extend(access.span('cast') for access in accesses if access['cast'])
    for start, end in sorted(edits, reverse=True):
        msl = msl[:start] + 'constant' + msl[end:]
    return msl
