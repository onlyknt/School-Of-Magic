#!/usr/bin/env python3
"""Sparse storage page-table walk gating (dmsh_rewrite.py sparse_storage):
adds dm_sparse_off (DMSH_SPARSE_OFF_FC), marks dmsh_sparse_storage_address_slow noinline,
and wraps dmsh_sparse_storage_address() so dm_sparse_off=true compiles out page-table walks
while dm_sparse_off=false or undefined calls the noinline helper."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
sys.path.insert(0, str(TOOLS))
import dmsh_abi as abi   # noqa: E402
import dmsh_chain   # noqa: E402
import dmsh_rewrite   # noqa: E402

SPARSE_SRC = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _23
{
    uint4 _m0[48];
};

struct _28
{
    uint _m0[1];
};

struct spvDescriptorSetBuffer0
{
    constant _23* cp_c27 [[id(0)]];
    const device _28* cp_s0 [[id(1)]];
};

static inline __attribute__((always_inline))
ulong dmsh_sparse_storage_address(bool _45, uint _46, uint4 _47)
{
    if ((!_45) && (_46 < _47.w))
    {
        uint _55 = _46 + _47.z;
        ulong _69 = *(reinterpret_cast<const device ulong*>(as_type<ulong>(uint2(_47.xy)) + (ulong(_55 >> 10u) << ulong(3u))));
        return (_69 != 0ul) ? (_69 + ulong((_55 & 1023u) << 2u)) : 0ul;
    }
    return 0ul;
}

kernel void main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], device uint* out [[buffer(1)]])
{
    bool _8642 = (uint(16) + (*spvDescriptorSet0.cp_c27)._m0[0].x) < (*spvDescriptorSet0.cp_c27)._m0[0].y;
    ulong _8650 = dmsh_sparse_storage_address(_8642, uint(16), (*spvDescriptorSet0.cp_c27)._m0[16]);
    uint _8657;
    if (_8650 != 0ul)
    {
        _8657 = *(reinterpret_cast<const device uint*>(_8650));
    }
    else
    {
        _8657 = _8642 ? (*spvDescriptorSet0.cp_s0)._m0[_8642 ? 16 : 0] : 0u;
    }
    out[0] = _8657;
    out[1] = uint(_8650 != 0ul);
}
'''

HOST_RUNNER = r'''#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// args: <metallib> <mode: default|true|false>
int main(int argc, char **argv) { @autoreleasepool {
    if (argc != 3) return 2;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return 3;
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&err];
    if (!lib) { fprintf(stderr, "%s\n", err.description.UTF8String); return 4; }
    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
    if (strcmp(argv[2], "default") != 0) {
        BOOL off = strcmp(argv[2], "true") == 0 ? YES : NO;
        [cv setConstantValue:&off type:MTLDataTypeBool atIndex:__SPARSE_OFF_FC__];
    }
    id<MTLFunction> fn = [lib newFunctionWithName:@"main0" constantValues:cv error:&err];
    if (!fn) { fprintf(stderr, "%s\n", err.description.UTF8String); return 5; }
    id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
    if (!pso) { fprintf(stderr, "%s\n", err.description.UTF8String); return 6; }

    // Page buffer with sentinel at word 16; page table entry 0 points to page buffer GPU address.
    id<MTLBuffer> page = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    id<MTLBuffer> pt = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    id<MTLBuffer> c27 = [dev newBufferWithLength:48 * 16 options:MTLResourceStorageModeShared];
    id<MTLBuffer> s0 = [dev newBufferWithLength:128 options:MTLResourceStorageModeShared];
    id<MTLBuffer> out = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    memset(page.contents, 0, page.length);
    memset(pt.contents, 0, pt.length);
    memset(c27.contents, 0, c27.length);
    memset(s0.contents, 0, s0.length);
    memset(out.contents, 0, out.length);

    ((uint32_t *)page.contents)[16] = 0xCAFEBABEu;
    ((uint64_t *)pt.contents)[0] = page.gpuAddress;
    uint32_t *c27w = (uint32_t *)c27.contents;
    // bounds entry 0: before = 0, total = 8 (so word 16 is out of direct bounds)
    c27w[0] = 0; c27w[1] = 8;
    // slot 16 page table metadata: addr_lo, addr_hi, first_page_bias=0, end_word=1024
    uint64_t ptAddr = pt.gpuAddress;
    c27w[16 * 4 + 0] = (uint32_t)(ptAddr & 0xffffffffu);
    c27w[16 * 4 + 1] = (uint32_t)(ptAddr >> 32);
    c27w[16 * 4 + 2] = 0;
    c27w[16 * 4 + 3] = 1024;

    id<MTLArgumentEncoder> ae = [fn newArgumentEncoderWithBufferIndex:0];
    id<MTLBuffer> ab = [dev newBufferWithLength:ae.encodedLength options:MTLResourceStorageModeShared];
    [ae setArgumentBuffer:ab offset:0];
    [ae setBuffer:c27 offset:0 atIndex:0];
    [ae setBuffer:s0 offset:0 atIndex:1];

    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:pso];
    [ce setBuffer:ab offset:0 atIndex:0];
    [ce setBuffer:out offset:0 atIndex:1];
    [ce useResource:c27 usage:MTLResourceUsageRead];
    [ce useResource:s0 usage:MTLResourceUsageRead];
    [ce useResource:pt usage:MTLResourceUsageRead];
    [ce useResource:page usage:MTLResourceUsageRead];
    [ce dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [ce endEncoding];
    [cb commit];
    [cb waitUntilCompleted];

    uint32_t *ow = (uint32_t *)out.contents;
    printf("%08x %u\n", ow[0], ow[1]);
    return 0;
} }
'''.replace('__SPARSE_OFF_FC__', str(abi.SPARSE_OFF_FC))


class SparseStorage(unittest.TestCase):
    def test_rewrite_adds_fc_noinline_and_wrapper(self):
        out = dmsh_rewrite.sparse_storage(SPARSE_SRC)
        self.assertIn(f'constant bool dm_sparse_off [[function_constant({abi.SPARSE_OFF_FC})]];\n', out)
        self.assertIn('using namespace metal;\nconstant bool dm_sparse_off', out)
        self.assertIn('static __attribute__((noinline))\nulong dmsh_sparse_storage_address_slow(bool _45, uint _46, uint4 _47)', out)
        self.assertIn(
            'static inline __attribute__((always_inline))\n'
            'ulong dmsh_sparse_storage_address(bool _in, uint _idx, uint4 _pt)\n'
            '{\n'
            '    if (is_function_constant_defined(dm_sparse_off) && dm_sparse_off) return 0ul;\n'
            '    return dmsh_sparse_storage_address_slow(_in, _idx, _pt);\n'
            '}',
            out,
        )
        # Call site stays unchanged and idempotent on re-run.
        self.assertIn('ulong _8650 = dmsh_sparse_storage_address(_8642, uint(16), (*spvDescriptorSet0.cp_c27)._m0[16]);', out)
        self.assertEqual(dmsh_rewrite.sparse_storage(out), out)

    def test_unchanged_without_helper(self):
        plain = '#include <metal_stdlib>\nusing namespace metal;\nkernel void main0() {}\n'
        self.assertIs(dmsh_rewrite.sparse_storage(plain), plain)

    def test_build_wiring(self):
        build = (TOOLS / 'dmsh_build.py').read_text()
        self.assertIn('dmsh_rewrite.sparse_storage(', build)

    @unittest.skipUnless(shutil.which('xcrun') and shutil.which('clang') and sys.platform == 'darwin', 'Metal compiler')
    def test_compiles_and_evaluates_for_true_false_and_undefined(self):
        rewritten = dmsh_rewrite.sparse_storage(SPARSE_SRC)
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            m, air, lib, ll = root / 'k.metal', root / 'k.air', root / 'k.metallib', root / 'k.ll'
            m.write_text(rewritten)
            subprocess.run([*dmsh_chain.mac_metal(), f'-fmodules-cache-path={root / "mod"}', str(m), '-o', str(air)], check=True, capture_output=True)
            subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(air), '-o', str(lib)], check=True, capture_output=True)
            # Slow helper keeps noinline in LLVM IR.
            subprocess.run(['xcrun', '-sdk', 'macosx', 'metal', '-S', '-emit-llvm', *dmsh_chain.mac_metal()[4:], f'-fmodules-cache-path={root / "mod"}', str(m), '-o', str(ll)],
                           check=True, capture_output=True)
            ll_text = ll.read_text()
            self.assertIn('dmsh_sparse_storage_address_slow', ll_text)
            self.assertRegex(ll_text, r'define .*dmsh_sparse_storage_address_slow.*#\d+')
            self.assertRegex(ll_text, r'attributes #\d+ = \{[^}]*\bnoinline\b')

            runner = root / 'runner'
            (root / 'runner.m').write_text(HOST_RUNNER)
            subprocess.run(['clang', '-O1', '-fobjc-arc', '-framework', 'Metal', '-framework', 'Foundation', str(root / 'runner.m'), '-o', str(runner)],
                           check=True, capture_output=True)

            results = {}
            for mode in ('true', 'false', 'default'):
                r = subprocess.run([str(runner), str(lib), mode], capture_output=True, text=True, timeout=30)
                if r.returncode == 3:
                    self.skipTest('no Metal device')
                self.assertEqual(r.returncode, 0, r.stderr)
                results[mode] = r.stdout.strip()
            self.assertEqual(results['true'], '00000000 0')
            self.assertEqual(results['false'], 'cafebabe 1')
            self.assertEqual(results['default'], 'cafebabe 1')


if __name__ == '__main__':
    unittest.main()
