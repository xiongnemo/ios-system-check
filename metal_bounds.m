// The Metal tab's checks of every call at its limits (metal.bounds.*), part of metal.m, which includes this file: the
// longest and the oddest lengths, all the slots at once, the smallest levels of a texture, descriptors copied by the
// thousand, objects made and let go by four threads. What they draw is checked, and the runner's watch over the heap
// (heapwatch.h) looks after each of them for a small block written over. Written 2027-01-01, after a game on the K40
// port was closed by the allocator for a damaged block, while every check of pixels passed.

static NSString *const kBoundsBytes =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "kernel void bounds_bytes(constant uchar *in [[buffer(0)]], constant uint &n [[buffer(1)]], device uint *out [[buffer(2)]]) {\n"
    "	uint s = 7;\n"
    "	for (uint i = 0; i < n; i++) { s = s * 31 + in[i]; }\n"
    "	out[0] = s;\n"
    "}\n";

static NSString *const kBoundsWriteArray =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "kernel void bounds_writearray(const array<texture2d<half, access::write>, 2> dst [[texture(14)]],\n"
    "    uint2 p [[thread_position_in_grid]]) {\n"
    "    if (p.x == 0 || p.x == 31 || p.y == 0 || p.y == 7) return;\n"
    "    half x = half(p.x) * 0.03125h, y = half(p.y) * 0.125h;\n"
    "    dst[0].write(half4(x, y, 0.25h, 1.0h), p);\n"
    "    dst[1].write(half4(y, x, 0.75h, 0.5h), p);\n"
    "}\n";

static NSString *const kBoundsSlots =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "kernel void bounds_slots(\n"
    "	constant uint &b0 [[buffer(0)]],\n"
    "	constant uint &b1 [[buffer(1)]],\n"
    "	constant uint &b2 [[buffer(2)]],\n"
    "	constant uint &b3 [[buffer(3)]],\n"
    "	constant uint &b4 [[buffer(4)]],\n"
    "	constant uint &b5 [[buffer(5)]],\n"
    "	constant uint &b6 [[buffer(6)]],\n"
    "	constant uint &b7 [[buffer(7)]],\n"
    "	constant uint &b8 [[buffer(8)]],\n"
    "	constant uint &b9 [[buffer(9)]],\n"
    "	constant uint &b10 [[buffer(10)]],\n"
    "	constant uint &b11 [[buffer(11)]],\n"
    "	constant uint &b12 [[buffer(12)]],\n"
    "	constant uint &b13 [[buffer(13)]],\n"
    "	constant uint &b14 [[buffer(14)]],\n"
    "	constant uint &b15 [[buffer(15)]],\n"
    "	constant uint &b16 [[buffer(16)]],\n"
    "	constant uint &b17 [[buffer(17)]],\n"
    "	constant uint &b18 [[buffer(18)]],\n"
    "	constant uint &b19 [[buffer(19)]],\n"
    "	constant uint &b20 [[buffer(20)]],\n"
    "	constant uint &b21 [[buffer(21)]],\n"
    "	constant uint &b22 [[buffer(22)]],\n"
    "	constant uint &b23 [[buffer(23)]],\n"
    "	constant uint &b24 [[buffer(24)]],\n"
    "	constant uint &b25 [[buffer(25)]],\n"
    "	constant uint &b26 [[buffer(26)]],\n"
    "	constant uint &b27 [[buffer(27)]],\n"
    "	constant uint &b28 [[buffer(28)]],\n"
    "	constant uint &b29 [[buffer(29)]],\n"
    "	device uint *out [[buffer(30)]],\n"
    "	texture2d<uint, access::read> t0 [[texture(0)]],\n"
    "	texture2d<uint, access::read> t1 [[texture(1)]],\n"
    "	texture2d<uint, access::read> t2 [[texture(2)]],\n"
    "	texture2d<uint, access::read> t3 [[texture(3)]],\n"
    "	texture2d<uint, access::read> t4 [[texture(4)]],\n"
    "	texture2d<uint, access::read> t5 [[texture(5)]],\n"
    "	texture2d<uint, access::read> t6 [[texture(6)]],\n"
    "	texture2d<uint, access::read> t7 [[texture(7)]],\n"
    "	texture2d<uint, access::read> t8 [[texture(8)]],\n"
    "	texture2d<uint, access::read> t9 [[texture(9)]],\n"
    "	texture2d<uint, access::read> t10 [[texture(10)]],\n"
    "	texture2d<uint, access::read> t11 [[texture(11)]],\n"
    "	texture2d<uint, access::read> t12 [[texture(12)]],\n"
    "	texture2d<uint, access::read> t13 [[texture(13)]],\n"
    "	texture2d<uint, access::read> t14 [[texture(14)]],\n"
    "	texture2d<uint, access::read> t15 [[texture(15)]],\n"
    "	texture2d<uint, access::read> t16 [[texture(16)]],\n"
    "	texture2d<uint, access::read> t17 [[texture(17)]],\n"
    "	texture2d<uint, access::read> t18 [[texture(18)]],\n"
    "	texture2d<uint, access::read> t19 [[texture(19)]],\n"
    "	texture2d<uint, access::read> t20 [[texture(20)]],\n"
    "	texture2d<uint, access::read> t21 [[texture(21)]],\n"
    "	texture2d<uint, access::read> t22 [[texture(22)]],\n"
    "	texture2d<uint, access::read> t23 [[texture(23)]],\n"
    "	texture2d<uint, access::read> t24 [[texture(24)]],\n"
    "	texture2d<uint, access::read> t25 [[texture(25)]],\n"
    "	texture2d<uint, access::read> t26 [[texture(26)]],\n"
    "	texture2d<uint, access::read> t27 [[texture(27)]],\n"
    "	texture2d<uint, access::read> t28 [[texture(28)]],\n"
    "	texture2d<uint, access::read> t29 [[texture(29)]],\n"
    "	texture2d<uint, access::read> t30 [[texture(30)]]) {\n"
    "	uint s = 0;\n"
    "	s = s * 3 + b0;\n"
    "	s = s * 3 + b1;\n"
    "	s = s * 3 + b2;\n"
    "	s = s * 3 + b3;\n"
    "	s = s * 3 + b4;\n"
    "	s = s * 3 + b5;\n"
    "	s = s * 3 + b6;\n"
    "	s = s * 3 + b7;\n"
    "	s = s * 3 + b8;\n"
    "	s = s * 3 + b9;\n"
    "	s = s * 3 + b10;\n"
    "	s = s * 3 + b11;\n"
    "	s = s * 3 + b12;\n"
    "	s = s * 3 + b13;\n"
    "	s = s * 3 + b14;\n"
    "	s = s * 3 + b15;\n"
    "	s = s * 3 + b16;\n"
    "	s = s * 3 + b17;\n"
    "	s = s * 3 + b18;\n"
    "	s = s * 3 + b19;\n"
    "	s = s * 3 + b20;\n"
    "	s = s * 3 + b21;\n"
    "	s = s * 3 + b22;\n"
    "	s = s * 3 + b23;\n"
    "	s = s * 3 + b24;\n"
    "	s = s * 3 + b25;\n"
    "	s = s * 3 + b26;\n"
    "	s = s * 3 + b27;\n"
    "	s = s * 3 + b28;\n"
    "	s = s * 3 + b29;\n"
    "	out[0] = s;\n"
    "	s = 0;\n"
    "	s = s * 3 + t0.read(uint2(0)).x;\n"
    "	s = s * 3 + t1.read(uint2(0)).x;\n"
    "	s = s * 3 + t2.read(uint2(0)).x;\n"
    "	s = s * 3 + t3.read(uint2(0)).x;\n"
    "	s = s * 3 + t4.read(uint2(0)).x;\n"
    "	s = s * 3 + t5.read(uint2(0)).x;\n"
    "	s = s * 3 + t6.read(uint2(0)).x;\n"
    "	s = s * 3 + t7.read(uint2(0)).x;\n"
    "	s = s * 3 + t8.read(uint2(0)).x;\n"
    "	s = s * 3 + t9.read(uint2(0)).x;\n"
    "	s = s * 3 + t10.read(uint2(0)).x;\n"
    "	s = s * 3 + t11.read(uint2(0)).x;\n"
    "	s = s * 3 + t12.read(uint2(0)).x;\n"
    "	s = s * 3 + t13.read(uint2(0)).x;\n"
    "	s = s * 3 + t14.read(uint2(0)).x;\n"
    "	s = s * 3 + t15.read(uint2(0)).x;\n"
    "	s = s * 3 + t16.read(uint2(0)).x;\n"
    "	s = s * 3 + t17.read(uint2(0)).x;\n"
    "	s = s * 3 + t18.read(uint2(0)).x;\n"
    "	s = s * 3 + t19.read(uint2(0)).x;\n"
    "	s = s * 3 + t20.read(uint2(0)).x;\n"
    "	s = s * 3 + t21.read(uint2(0)).x;\n"
    "	s = s * 3 + t22.read(uint2(0)).x;\n"
    "	s = s * 3 + t23.read(uint2(0)).x;\n"
    "	s = s * 3 + t24.read(uint2(0)).x;\n"
    "	s = s * 3 + t25.read(uint2(0)).x;\n"
    "	s = s * 3 + t26.read(uint2(0)).x;\n"
    "	s = s * 3 + t27.read(uint2(0)).x;\n"
    "	s = s * 3 + t28.read(uint2(0)).x;\n"
    "	s = s * 3 + t29.read(uint2(0)).x;\n"
    "	s = s * 3 + t30.read(uint2(0)).x;\n"
    "	out[1] = s;\n"
    "}\n";

static NSString *const kBoundsSamplers =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "kernel void bounds_samplers(device float *out [[buffer(0)]], texture2d<float> t [[texture(0)]],\n"
    "	sampler s0 [[sampler(0)]],\n"
    "	sampler s1 [[sampler(1)]],\n"
    "	sampler s2 [[sampler(2)]],\n"
    "	sampler s3 [[sampler(3)]],\n"
    "	sampler s4 [[sampler(4)]],\n"
    "	sampler s5 [[sampler(5)]],\n"
    "	sampler s6 [[sampler(6)]],\n"
    "	sampler s7 [[sampler(7)]],\n"
    "	sampler s8 [[sampler(8)]],\n"
    "	sampler s9 [[sampler(9)]],\n"
    "	sampler s10 [[sampler(10)]],\n"
    "	sampler s11 [[sampler(11)]],\n"
    "	sampler s12 [[sampler(12)]],\n"
    "	sampler s13 [[sampler(13)]],\n"
    "	sampler s14 [[sampler(14)]],\n"
    "	sampler s15 [[sampler(15)]]) {\n"
    "	out[0] = t.sample(s0, float2(1.25, 0.5), level(0)).x;\n"
    "	out[1] = t.sample(s1, float2(1.25, 0.5), level(0)).x;\n"
    "	out[2] = t.sample(s2, float2(1.25, 0.5), level(0)).x;\n"
    "	out[3] = t.sample(s3, float2(1.25, 0.5), level(0)).x;\n"
    "	out[4] = t.sample(s4, float2(1.25, 0.5), level(0)).x;\n"
    "	out[5] = t.sample(s5, float2(1.25, 0.5), level(0)).x;\n"
    "	out[6] = t.sample(s6, float2(1.25, 0.5), level(0)).x;\n"
    "	out[7] = t.sample(s7, float2(1.25, 0.5), level(0)).x;\n"
    "	out[8] = t.sample(s8, float2(1.25, 0.5), level(0)).x;\n"
    "	out[9] = t.sample(s9, float2(1.25, 0.5), level(0)).x;\n"
    "	out[10] = t.sample(s10, float2(1.25, 0.5), level(0)).x;\n"
    "	out[11] = t.sample(s11, float2(1.25, 0.5), level(0)).x;\n"
    "	out[12] = t.sample(s12, float2(1.25, 0.5), level(0)).x;\n"
    "	out[13] = t.sample(s13, float2(1.25, 0.5), level(0)).x;\n"
    "	out[14] = t.sample(s14, float2(1.25, 0.5), level(0)).x;\n"
    "	out[15] = t.sample(s15, float2(1.25, 0.5), level(0)).x;\n"
    "}\n";

static NSString *const kBoundsVertex =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct In {\n"
    "	float a0 [[attribute(0)]];\n"
    "	float a1 [[attribute(1)]];\n"
    "	float a2 [[attribute(2)]];\n"
    "	float a3 [[attribute(3)]];\n"
    "	float a4 [[attribute(4)]];\n"
    "	float a5 [[attribute(5)]];\n"
    "	float a6 [[attribute(6)]];\n"
    "	float a7 [[attribute(7)]];\n"
    "	float a8 [[attribute(8)]];\n"
    "	float a9 [[attribute(9)]];\n"
    "	float a10 [[attribute(10)]];\n"
    "	float a11 [[attribute(11)]];\n"
    "	float a12 [[attribute(12)]];\n"
    "	float a13 [[attribute(13)]];\n"
    "	float a14 [[attribute(14)]];\n"
    "	float a15 [[attribute(15)]];\n"
    "	float a16 [[attribute(16)]];\n"
    "	float a17 [[attribute(17)]];\n"
    "	float a18 [[attribute(18)]];\n"
    "	float a19 [[attribute(19)]];\n"
    "	float a20 [[attribute(20)]];\n"
    "	float a21 [[attribute(21)]];\n"
    "	float a22 [[attribute(22)]];\n"
    "	float a23 [[attribute(23)]];\n"
    "	float a24 [[attribute(24)]];\n"
    "	float a25 [[attribute(25)]];\n"
    "	float a26 [[attribute(26)]];\n"
    "	float a27 [[attribute(27)]];\n"
    "	float a28 [[attribute(28)]];\n"
    "	float a29 [[attribute(29)]];\n"
    "	float a30 [[attribute(30)]];\n"
    "};\n"
    "struct Out { float4 at [[position]]; float sum [[flat]]; };\n"
    "vertex Out bounds_v(In in [[stage_in]], uint id [[vertex_id]]) {\n"
    "	float s = 0;\n"
    "	s += in.a0 * 1;\n"
    "	s += in.a1 * 2;\n"
    "	s += in.a2 * 3;\n"
    "	s += in.a3 * 4;\n"
    "	s += in.a4 * 5;\n"
    "	s += in.a5 * 6;\n"
    "	s += in.a6 * 7;\n"
    "	s += in.a7 * 8;\n"
    "	s += in.a8 * 9;\n"
    "	s += in.a9 * 10;\n"
    "	s += in.a10 * 11;\n"
    "	s += in.a11 * 12;\n"
    "	s += in.a12 * 13;\n"
    "	s += in.a13 * 14;\n"
    "	s += in.a14 * 15;\n"
    "	s += in.a15 * 16;\n"
    "	s += in.a16 * 17;\n"
    "	s += in.a17 * 18;\n"
    "	s += in.a18 * 19;\n"
    "	s += in.a19 * 20;\n"
    "	s += in.a20 * 21;\n"
    "	s += in.a21 * 22;\n"
    "	s += in.a22 * 23;\n"
    "	s += in.a23 * 24;\n"
    "	s += in.a24 * 25;\n"
    "	s += in.a25 * 26;\n"
    "	s += in.a26 * 27;\n"
    "	s += in.a27 * 28;\n"
    "	s += in.a28 * 29;\n"
    "	s += in.a29 * 30;\n"
    "	s += in.a30 * 31;\n"
    "	Out o;\n"
    "	o.at = float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);\n"
    "	o.sum = s;\n"
    "	return o;\n"
    "}\n"
    "fragment float bounds_f(Out in [[stage_in]]) { return in.sum; }\n";

static NSString *const kBoundsTargets =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct Eight {\n"
    "	float4 c0 [[color(0)]];\n"
    "	float4 c1 [[color(1)]];\n"
    "	float4 c2 [[color(2)]];\n"
    "	float4 c3 [[color(3)]];\n"
    "	float4 c4 [[color(4)]];\n"
    "	float4 c5 [[color(5)]];\n"
    "	float4 c6 [[color(6)]];\n"
    "	float4 c7 [[color(7)]];\n"
    "};\n"
    "vertex float4 bounds_tv(uint id [[vertex_id]]) { return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1); }\n"
    "fragment Eight bounds_tf(constant float4 *colours [[buffer(0)]]) {\n"
    "	Eight o;\n"
    "	o.c0 = colours[0];\n"
    "	o.c1 = colours[1];\n"
    "	o.c2 = colours[2];\n"
    "	o.c3 = colours[3];\n"
    "	o.c4 = colours[4];\n"
    "	o.c5 = colours[5];\n"
    "	o.c6 = colours[6];\n"
    "	o.c7 = colours[7];\n"
    "	return o;\n"
    "}\n";

static NSString *const kBoundsDraws =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct DOut { float4 at [[position]]; uint value [[flat]]; };\n"
    "vertex DOut bounds_dv(uint id [[vertex_id]], uint instance [[instance_id]], constant uint &base [[buffer(0)]]) {\n"
    "	DOut o;\n"
    "	uint corner = id - base;\n"
    "	o.at = float4(corner == 1 ? 3 : -1, corner == 2 ? 3 : -1, 0, 1);\n"
    "	o.value = instance * 65536 + id;\n"
    "	return o;\n"
    "}\n"
    "fragment uint bounds_df(DOut in [[stage_in]]) { return in.value; }\n";

static NSString *const kBoundsViews =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "vertex float4 bounds_vv(uint id [[vertex_id]]) { return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1); }\n"
    "fragment float4 bounds_vf(texture2d<float> a [[texture(0)]], texture2d<float> b [[texture(1)]]) {\n"
    "	constexpr sampler s(coord::normalized, filter::nearest);\n"
    "	return a.sample(s, float2(0.5)) * 0.5 + b.sample(s, float2(0.5)) * 0.5;\n"
    "}\n";

static NSString *const kBoundsLayers =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "constexpr sampler near_(coord::normalized, address::clamp_to_edge, filter::nearest, mip_filter::nearest);\n"
    "kernel void bounds_array(texture2d_array<float> t [[texture(0)]], constant uint2 *which [[buffer(0)]], device float4 *out [[buffer(1)]],\n"
    "    uint i [[thread_position_in_grid]]) {\n"
    "	out[i] = t.sample(near_, float2(0.5), which[i].y, level(float(which[i].x)));\n"
    "}\n"
    "kernel void bounds_cube(texturecube<float> t [[texture(0)]], constant uint2 *which [[buffer(0)]], device float4 *out [[buffer(1)]],\n"
    "    uint i [[thread_position_in_grid]]) {\n"
    "	const float side = which[i].y % 2 == 0 ? 1.0f : -1.0f;\n"
    "	const uint axis = which[i].y / 2;\n"
    "	out[i] = t.sample(near_, float3(axis == 0 ? side : 0.0f, axis == 1 ? side : 0.0f, axis == 2 ? side : 0.0f), level(float(which[i].x)));\n"
    "}\n"
    "kernel void bounds_volume(texture3d<float> t [[texture(0)]], constant uint2 *which [[buffer(0)]], device float4 *out [[buffer(1)]],\n"
    "    uint i [[thread_position_in_grid]]) {\n"
    "	const float planes = float(max(1u, t.get_depth(0) >> which[i].x));\n"
    "	out[i] = t.sample(near_, float3(0.5, 0.5, (float(which[i].y) + 0.5f) / planes), level(float(which[i].x)));\n"
    "}\n";

static NSString *const kBoundsLate =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "vertex float4 bounds_lv(uint id [[vertex_id]]) { return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1); }\n"
    "fragment float4 bounds_lf(constant float4 &colour [[buffer(0)]]) { return colour; }\n";

static NSString *const kBoundsMixed =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "kernel void bounds_mixed(texture2d<float, access::write> to [[texture(0)]], texture2d<float> low [[texture(1)]], texture2d<float> high [[texture(30)]],\n"
    "    sampler s [[sampler(0)]], device float2 *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
    "	out[i] = float2(low.sample(s, float2(1.25f, 0.5f), level(0)).x, high.sample(s, float2(1.25f, 0.5f), level(0)).x);\n"
    "	to.write(float4(out[i], 0, 1), uint2(i, 0));\n"
    "}\n";

static id<MTLFunction>
bounds_function(MetalTest *t, NSString *source, NSString *name)
{
	NSError *error = nil;
	id<MTLLibrary> lib = [g_device newLibraryWithSource:source options:nil error:&error];
	id<MTLFunction> f = [lib newFunctionWithName:name];

	if (f == nil) {
		[t fail:@"%@: %@", name, lib == nil ? error.localizedDescription : @"not in its library"];
	}
	return f;
}

static id<MTLComputePipelineState>
bounds_compute(MetalTest *t, NSString *source, NSString *name)
{
	NSError *error = nil;
	id<MTLFunction> f = bounds_function(t, source, name);
	id<MTLComputePipelineState> pipe = f != nil ? [g_device newComputePipelineStateWithFunction:f error:&error] : nil;

	if (f != nil && pipe == nil) {
		[t fail:@"%@'s pipeline: %@", name, error.localizedDescription];
	}
	return pipe;
}

/* a texture the size asked for, of one level and one slice, that the processor reads and the GPU draws in or reads */
static id<MTLTexture>
bounds_texture(MTLPixelFormat format, NSUInteger width, NSUInteger height, MTLTextureUsage usage)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height
	    mipmapped:NO];

	d.usage = usage;
	d.storageMode = MTLStorageModeShared;
	return [g_device newTextureWithDescriptor:d];
}

/* a small number that is the same in every run */
static uint32_t
bounds_random(uint32_t *state)
{
	*state = *state * 1664525u + 1013904223u;
	return *state >> 8;
}

/*
 * setBytes: of every length a small copy is likely to round wrongly, from blocks of exactly that length, up to the
 * 4,096 bytes it may have, in one encoder: each dispatch has a copy of its own.
 */
static void
test_bounds_bytes(MetalTest *t)
{
	NSMutableIndexSet *lengths = [NSMutableIndexSet indexSetWithIndexesInRange:NSMakeRange(1, 70)];
	id<MTLComputePipelineState> pipe;
	id<MTLCommandBuffer> buffer;
	id<MTLComputeCommandEncoder> e;
	id<MTLBuffer> out;
	uint32_t *want, seed = 1;
	__block NSUInteger n = 0;
	NSUInteger wrong = 0, first = 0;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	for (NSUInteger p = 128; p <= 4096; p *= 2) {
		[lengths addIndexesInRange:NSMakeRange(p - 1, p == 4096 ? 2 : 3)];
	}
	if ((pipe = bounds_compute(t, kBoundsBytes, @"bounds_bytes")) == nil) {
		return;
	}
	out = [g_device newBufferWithLength:lengths.count * 4 options:MTLResourceStorageModeShared];
	want = calloc(lengths.count, 4);
	buffer = [[g_device newCommandQueue] commandBuffer];
	e = [buffer computeCommandEncoder];
	[e setComputePipelineState:pipe];
	for (NSUInteger length = lengths.firstIndex; length != NSNotFound; length = [lengths indexGreaterThanIndex:length], n++) {
		uint8_t *data = malloc(length);
		uint32_t count = (uint32_t)length;

		want[n] = 7;
		for (NSUInteger i = 0; i < length; i++) {
			data[i] = (uint8_t)bounds_random(&seed);
			want[n] = want[n] * 31 + data[i];
		}
		[e setBytes:data length:length atIndex:0];
		[e setBytes:&count length:sizeof(count) atIndex:1];
		[e setBuffer:out offset:n * 4 atIndex:2];
		[e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
		/* (its own copy by then, or it is wrong) */
		memset(data, 0xee, length);
		free(data);
	}
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		free(want);
		[t fail:@"%@", problem];
		return;
	}
	for (NSUInteger i = 0; i < n; i++) {
		if (((uint32_t *)out.contents)[i] != want[i]) {
			first = wrong++ == 0 ? i : first;
		}
	}
	free(want);
	if (wrong != 0) {
		[t fail:@"%lu of %lu lengths arrived wrong, the first the %lu. of them", (unsigned long)wrong, (unsigned long)n,
		    (unsigned long)first + 1];
	} else {
		[t pass:@"%lu lengths from 1 to 4096 bytes, each from a block of exactly that size", (unsigned long)n];
	}
}

/* Every slot of a stage at once: 31 buffers and 31 textures, by one call for all and with each offset moved after it;
 * 16 samplers, with their levels held. */
static void
test_bounds_slots(MetalTest *t)
{
	id<MTLComputePipelineState> pipe, sampled;
	id<MTLBuffer> buffers[31], out;
	id<MTLTexture> textures[31], ramp;
	id<MTLSamplerState> samplers[16];
	NSUInteger offsets[31];
	float lodMin[16], lodMax[16], wantSample[16];
	uint32_t wantBuffers = 0, wantTextures = 0, *got;
	const uint8_t row[4] = { 10, 60, 160, 250 };
	id<MTLCommandBuffer> buffer;
	id<MTLComputeCommandEncoder> e;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((pipe = bounds_compute(t, kBoundsSlots, @"bounds_slots")) == nil ||
	    (sampled = bounds_compute(t, kBoundsSamplers, @"bounds_samplers")) == nil) {
		return;
	}
	out = [g_device newBufferWithLength:256 options:MTLResourceStorageModeShared];
	for (uint32_t i = 0; i < 31; i++) {
		uint32_t value = i * 7 + 5;

		buffers[i] = i < 30 ? [g_device newBufferWithLength:1024 options:MTLResourceStorageModeShared] : out;
		offsets[i] = i < 30 ? 256 * (i % 4) : 0;
		if (i < 30) {
			memset(buffers[i].contents, 0xff, 1024);
			((uint32_t *)buffers[i].contents)[offsets[i] / 4] = i * 1000 + 1;
			wantBuffers = wantBuffers * 3 + i * 1000 + 1;
		}
		textures[i] = bounds_texture(MTLPixelFormatR32Uint, 1, 1, MTLTextureUsageShaderRead);
		[textures[i] replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&value bytesPerRow:4];
		wantTextures = wantTextures * 3 + value;
	}
	ramp = bounds_texture(MTLPixelFormatR8Unorm, 4, 1, MTLTextureUsageShaderRead);
	[ramp replaceRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0 withBytes:row bytesPerRow:4];
	for (unsigned i = 0; i < 16; i++) {
		MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];

		/* (nearest at 1.25: the last texel where the edge holds, the first again where it repeats) */
		d.sAddressMode = i % 2 ? MTLSamplerAddressModeRepeat : MTLSamplerAddressModeClampToEdge;
		samplers[i] = [g_device newSamplerStateWithDescriptor:d];
		lodMin[i] = 0;
		lodMax[i] = (float)i;
		wantSample[i] = (i % 2 ? row[1] : row[3]) / 255.0f;
	}
	buffer = [[g_device newCommandQueue] commandBuffer];
	e = [buffer computeCommandEncoder];
	[e setComputePipelineState:pipe];
	{
		NSUInteger zero[31] = { 0 };

		[e setBuffers:buffers offsets:zero withRange:NSMakeRange(0, 31)];
		for (NSUInteger i = 0; i < 31; i++) {
			[e setBufferOffset:offsets[i] atIndex:i];
		}
	}
	[e setTextures:textures withRange:NSMakeRange(0, 31)];
	[e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
	[e setComputePipelineState:sampled];
	[e setBuffer:out offset:16 atIndex:0];
	[e setTexture:ramp atIndex:0];
	[e setSamplerStates:samplers lodMinClamps:lodMin lodMaxClamps:lodMax withRange:NSMakeRange(0, 16)];
	[e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	got = out.contents;
	if (got[0] != wantBuffers || got[1] != wantTextures) {
		[t fail:@"30 buffers give %u (%u wanted), 31 textures %u (%u wanted)", got[0], wantBuffers, got[1], wantTextures];
		return;
	}
	for (unsigned i = 0; i < 16; i++) {
		float value = ((float *)out.contents)[4 + i];

		if (fabsf(value - wantSample[i]) > 0.002f) {
			[t fail:@"sampler %u reads %.4f, %.4f wanted", i, value, wantSample[i]];
			return;
		}
	}
	[t pass:@"31 buffers, 31 textures and 16 samplers of one stage, set by one call each, the offsets moved after"];
}

static void
bounds_writearray_expected(uint16_t want[4], unsigned x, unsigned y, unsigned second)
{
	if (!x || x == 31 || !y || y == 7) {
		memset(want, 0x44, 4 * sizeof(*want));
	} else {
		/* All four channels are exactly representable binary fractions. */
		const __fp16 rgba[4] = {
			second ? y / 8.f : x / 32.f, second ? x / 32.f : y / 8.f,
			second ? 0.75f : 0.25f, second ? 0.5f : 1.f
		};
		memcpy(want, rgba, sizeof(rgba));
	}
}

/* The last two writable images on the K40's 16.5 driver, both in one direct argument.
 * Check the stores and the untouched border. Then reverse the bindings on the same pipeline. */
static void
test_bounds_writearray(MetalTest *t)
{
	id<MTLComputePipelineState> pipe;
	id<MTLCommandQueue> queue;
	id<MTLTexture> images[2];
	MTLRegion all = MTLRegionMake2D(0, 0, 32, 8);
	uint16_t pixels[8][32][4];

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((pipe = bounds_compute(t, kBoundsWriteArray, @"bounds_writearray")) == nil) {
		return;
	}
	queue = [g_device newCommandQueue];
	for (unsigned i = 0; i < 2; i++) {
		images[i] = bounds_texture(MTLPixelFormatRGBA16Float, 32, 8, MTLTextureUsageShaderWrite);
		if (!images[i]) {
			[t fail:@"could not allocate output %u", i];
			return;
		}
		/* A representable half other than any of the test values, including zero. */
		memset(pixels, 0x44, sizeof(pixels));
		[images[i] replaceRegion:all mipmapLevel:0 withBytes:pixels bytesPerRow:sizeof(pixels[0])];
	}
	for (unsigned pass = 0; pass < 2; pass++) {
		NSString *problem = nil;
		id<MTLCommandBuffer> buffer = [queue commandBuffer];
		id<MTLComputeCommandEncoder> e = [buffer computeCommandEncoder];
		if (!e) {
			[t fail:@"no encoder for write array"];
			return;
		}
		[e setComputePipelineState:pipe];
		if (pass == 0) {
			[e setTextures:images withRange:NSMakeRange(14, 2)];
		} else {
			[e setTexture:images[1] atIndex:14];
			[e setTexture:images[0] atIndex:15];
		}
		[e dispatchThreadgroups:MTLSizeMake(4, 2, 1) threadsPerThreadgroup:MTLSizeMake(8, 4, 1)];
		[e endEncoding];
		if (!finish(buffer, &problem)) {
			[t fail:@"write array pass %u: %@", pass + 1, problem];
			return;
		}
		for (unsigned i = 0; i < 2; i++) {
			memset(pixels, 0, sizeof(pixels));
			[images[i] getBytes:pixels bytesPerRow:sizeof(pixels[0]) fromRegion:all mipmapLevel:0];
			for (unsigned y = 0; y < 8; y++) {
				for (unsigned x = 0; x < 32; x++) {
					uint16_t want[4];
					bounds_writearray_expected(want, x, y, i ^ pass);
					if (memcmp(pixels[y][x], want, sizeof(want))) {
						[t fail:@"write array pass %u, image %u (slot %u) differs at texel %u",
						    pass + 1, i, 14 + (i ^ pass), y * 32 + x];
						return;
					}
				}
			}
		}
	}
	[t pass:@"two half4 images at 14 and 15, both stores and borders exact before and after reversing the bindings"];
}

/* The same 64 numbers of a table, read for every pixel of a picture: from a buffer the function only reads (device const), from
 * constant memory and from a texture. Each sum is compared with the processor's. The times are the GPU's own and only said:
 * on an A650 the first kind of read went past the texture cache and cost six times the third (January 2027). */
static NSString *const kReadPrice =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "static uint place(uint2 p, uint k) { return (p.x * 7 + p.y * 13 + k * 37) & 4095; }\n"
    "kernel void price_device(device const uint *t [[buffer(0)]], texture2d<uint, access::write> dst [[texture(0)]],\n"
    "    uint2 p [[thread_position_in_grid]]) {\n"
    "    uint s = 0;\n"
    "    for (uint k = 0; k < 64; k++) s += t[place(p, k)];\n"
    "    dst.write(uint4(s, 0, 0, 0), p);\n"
    "}\n"
    "kernel void price_constant(constant uint *t [[buffer(0)]], texture2d<uint, access::write> dst [[texture(0)]],\n"
    "    uint2 p [[thread_position_in_grid]]) {\n"
    "    uint s = 0;\n"
    "    for (uint k = 0; k < 64; k++) s += t[place(p, k)];\n"
    "    dst.write(uint4(s, 0, 0, 0), p);\n"
    "}\n"
    "kernel void price_texture(texture2d<uint, access::read> t [[texture(1)]], texture2d<uint, access::write> dst [[texture(0)]],\n"
    "    uint2 p [[thread_position_in_grid]]) {\n"
    "    uint s = 0;\n"
    "    for (uint k = 0; k < 64; k++) { uint n = place(p, k); s += t.read(uint2(n & 63, n >> 6)).x; }\n"
    "    dst.write(uint4(s, 0, 0, 0), p);\n"
    "}\n";

static void
test_read_price(MetalTest *t)
{
	static NSString *const names[] = { @"price_device", @"price_constant", @"price_texture" };
	enum { PRICE_SIDE = 512, PRICE_TABLE = 4096, PRICE_TURNS = 8 };
	static uint32_t table[PRICE_TABLE], *want, *got;
	double ms[3] = { 0, 0, 0 };
	MTLRegion all = MTLRegionMake2D(0, 0, PRICE_SIDE, PRICE_SIDE);

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	for (unsigned i = 0; i < PRICE_TABLE; i++) {
		table[i] = i * 2654435761u >> 7;
	}
	id<MTLBuffer> buffer = [g_device newBufferWithBytes:table length:sizeof(table) options:MTLResourceStorageModeShared];
	id<MTLTexture> dst = bounds_texture(MTLPixelFormatR32Uint, PRICE_SIDE, PRICE_SIDE, MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead);
	id<MTLTexture> src = bounds_texture(MTLPixelFormatR32Uint, 64, 64, MTLTextureUsageShaderRead);
	id<MTLCommandQueue> queue = [g_device newCommandQueue];
	if (want == NULL) {
		want = malloc(PRICE_SIDE * PRICE_SIDE * sizeof(*want));
		got = malloc(PRICE_SIDE * PRICE_SIDE * sizeof(*got));
	}
	if (!buffer || !dst || !src || !queue || !want || !got) {
		[t fail:@"could not allocate the table or the picture"];
		return;
	}
	[src replaceRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0 withBytes:table bytesPerRow:64 * sizeof(uint32_t)];
	for (unsigned y = 0; y < PRICE_SIDE; y++) {
		for (unsigned x = 0; x < PRICE_SIDE; x++) {
			uint32_t s = 0;
			for (unsigned k = 0; k < 64; k++) s += table[(x * 7 + y * 13 + k * 37) & (PRICE_TABLE - 1)];
			want[y * PRICE_SIDE + x] = s;
		}
	}
	id<MTLComputePipelineState> pipes[3];
	for (unsigned i = 0; i < 3; i++) {
		if ((pipes[i] = bounds_compute(t, kReadPrice, names[i])) == nil) return;
	}
	/* by turns, so that the clock's changes meet all three */
	for (unsigned turn = 0; turn < PRICE_TURNS; turn++) {
		for (unsigned i = 0; i < 3; i++) {
			NSString *problem = nil;
			id<MTLCommandBuffer> commands = [queue commandBuffer];
			id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];

			[e setComputePipelineState:pipes[i]];
			[e setBuffer:buffer offset:0 atIndex:0];
			[e setTexture:dst atIndex:0];
			[e setTexture:src atIndex:1];
			[e dispatchThreadgroups:MTLSizeMake(PRICE_SIDE / 8, PRICE_SIDE / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
			[e endEncoding];
			if (!finish(commands, &problem)) {
				[t fail:@"%@, turn %u: %@", names[i], turn + 1, problem];
				return;
			}
			if (turn >= PRICE_TURNS / 2) ms[i] += (commands.GPUEndTime - commands.GPUStartTime) * 1e3 / (PRICE_TURNS / 2);
			memset(got, 0, PRICE_SIDE * PRICE_SIDE * sizeof(*got));
			[dst getBytes:got bytesPerRow:PRICE_SIDE * sizeof(uint32_t) fromRegion:all mipmapLevel:0];
			for (unsigned n = 0; n < PRICE_SIDE * PRICE_SIDE; n++) {
				if (got[n] != want[n]) {
					[t fail:@"%@, turn %u: pixel %u,%u is %u, not %u", names[i], turn + 1, n % PRICE_SIDE, n / PRICE_SIDE, got[n], want[n]];
					return;
				}
			}
		}
	}
	[t pass:@"64 numbers a pixel, every sum right; %ux%u pixels took %.2f ms from a read-only buffer, %.2f from constant memory, %.2f from a texture",
	    (unsigned)PRICE_SIDE, (unsigned)PRICE_SIDE, ms[0], ms[1], ms[2]];
}
/*
 * Buffers a function only reads (device const), which a driver may read another way than those it writes: numbers of four,
 * two and one byte from buffers bound at every offset of a cache line's first 64 bytes, the last whole number of a buffer
 * whose length is no multiple of four, in a vertex, a fragment and a compute function; numbers the GPU wrote a moment ago
 * in the same command buffer, or the processor between two; and next to an output that is a shared surface or comes from
 * the same heap as the numbers.
 */
static NSString *const kReadOnly =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct ro_v { float4 at [[position]]; uint4 few [[flat]]; };\n"
    "static uint pick(uint n, uint count) { return count - 1 - n % count; }\n"
    "vertex ro_v ro_vertex(uint n [[vertex_id]], device const uint *w [[buffer(0)]], constant uint4 &c [[buffer(3)]]) {\n"
    "    ro_v o;\n"
    "    o.at = float4(n == 1 ? 3.0f : -1.0f, n == 2 ? 3.0f : -1.0f, 0, 1);\n"
    "    o.few = uint4(w[c.x - 1], w[c.x - 2], w[0], w[1]);\n"
    "    return o;\n"
    "}\n"
    "fragment uint4 ro_fragment(ro_v in [[stage_in]], device const uint *w [[buffer(0)]], device const ushort *h [[buffer(1)]],\n"
    "    device const uchar *b [[buffer(2)]], constant uint4 &c [[buffer(3)]]) {\n"
    "    uint n = uint(in.at.y) * 16 + uint(in.at.x);\n"
    "    return uint4(w[pick(n, c.x)], h[pick(n, c.y)], b[pick(n, c.z)], in.few[n & 3]);\n"
    "}\n"
    "kernel void ro_compute(device const uint *w [[buffer(0)]], device const ushort *h [[buffer(1)]],\n"
    "    device const uchar *b [[buffer(2)]], constant uint4 &c [[buffer(3)]], texture2d<uint, access::write> dst [[texture(0)]],\n"
    "    uint2 p [[thread_position_in_grid]]) {\n"
    "    uint n = p.y * 16 + p.x;\n"
    "    uint4 few = uint4(w[c.x - 1], w[c.x - 2], w[0], w[1]);\n"
    "    dst.write(uint4(w[pick(n, c.x)], h[pick(n, c.y)], b[pick(n, c.z)], few[n & 3]), p);\n"
    "}\n"
    "kernel void ro_writer(device uint *w [[buffer(0)]], constant uint &key [[buffer(1)]], uint n [[thread_position_in_grid]]) {\n"
    "    w[n] = n * 2654435761u ^ key;\n"
    "}\n"
    "kernel void ro_colour(device const uint *w [[buffer(0)]], texture2d<float, access::write> dst [[texture(0)]],\n"
    "    uint2 p [[thread_position_in_grid]]) {\n"
    "    uint v = w[p.y * 16 + p.x];\n"
    "    dst.write(float4(v & 255, v >> 8 & 255, v >> 16 & 255, v >> 24) / 255.0f, p);\n"
    "}\n";

enum { RO_SIDE = 16, RO_TEXELS = RO_SIDE * RO_SIDE, RO_ROUNDS = 24 };

/* the picture a draw (or a dispatch) of these three buffers at these places makes, as the processor says; the number of wrong
 * texels, the first of them in AT, the channel in CHANNEL */
static unsigned
ro_wrong(id<MTLTexture> image, const uint32_t *w, const uint8_t *h, const uint8_t *b, const uint32_t count[4], unsigned *at,
    unsigned *channel)
{
	static uint32_t got[RO_TEXELS][4];
	unsigned wrong = 0;

	memset(got, 0, sizeof(got));
	[image getBytes:got bytesPerRow:RO_SIDE * 16 fromRegion:MTLRegionMake2D(0, 0, RO_SIDE, RO_SIDE) mipmapLevel:0];
	for (unsigned n = 0; n < RO_TEXELS; n++) {
		const uint32_t few[4] = { w[count[0] - 1], w[count[0] - 2], w[0], w[1] };
		uint16_t half;
		uint32_t want[4];

		memcpy(&half, h + 2 * (count[1] - 1 - n % count[1]), 2);
		want[0] = w[count[0] - 1 - n % count[0]];
		want[1] = half;
		want[2] = b[count[2] - 1 - n % count[2]];
		want[3] = few[n & 3];
		for (unsigned k = 0; k < 4; k++) {
			if (got[n][k] != want[k] && wrong++ == 0) {
				*at = n;
				*channel = k;
			}
		}
	}
	return wrong;
}

static void
ro_draw(id<MTLCommandBuffer> commands, id<MTLRenderPipelineState> draw, id<MTLComputePipelineState> compute, id<MTLTexture> image,
    id<MTLBuffer> const buffers[3], const NSUInteger offsets[3], const uint32_t count[4])
{
	if (draw != nil) {
		MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
		id<MTLRenderCommandEncoder> e;

		pass.colorAttachments[0].texture = image;
		pass.colorAttachments[0].loadAction = MTLLoadActionClear;
		pass.colorAttachments[0].storeAction = MTLStoreActionStore;
		e = [commands renderCommandEncoderWithDescriptor:pass];
		[e setRenderPipelineState:draw];
		[e setVertexBuffer:buffers[0] offset:offsets[0] atIndex:0];
		[e setVertexBytes:count length:16 atIndex:3];
		for (NSUInteger i = 0; i < 3; i++) {
			[e setFragmentBuffer:buffers[i] offset:offsets[i] atIndex:i];
		}
		[e setFragmentBytes:count length:16 atIndex:3];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[e endEncoding];
	} else {
		id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];

		[e setComputePipelineState:compute];
		for (NSUInteger i = 0; i < 3; i++) {
			[e setBuffer:buffers[i] offset:offsets[i] atIndex:i];
		}
		[e setBytes:count length:16 atIndex:3];
		[e setTexture:image atIndex:0];
		[e dispatchThreadgroups:MTLSizeMake(RO_SIDE / 8, RO_SIDE / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		[e endEncoding];
	}
}

static void
test_read_only(MetalTest *t)
{
	static NSString *const ways[] = { @"a compute function", @"a draw" };
	static NSString *const channels[] = { @"uint", @"ushort", @"uchar", @"vertex function's uint" };
	/* what each part asks: whole words throughout; buffers that end inside a word; numbers that do not begin at a word */
	static NSString *const parts[] = { @"whole words", @"lengths of 510 and 255 bytes", @"offsets that are no multiple of four" };
	const NSUInteger lengths[3] = { 1024, 512, 256 };
	NSMutableArray<NSString *> *faults = [NSMutableArray array];
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	id<MTLComputePipelineState> compute, writer, colour;
	id<MTLRenderPipelineState> draw;
	id<MTLTexture> images[RO_ROUNDS];
	id<MTLBuffer> buffers[3], keys;
	id<MTLCommandQueue> queue;
	id<MTLCommandBuffer> commands;
	NSError *error = nil;
	NSString *problem = nil;
	uint32_t seed = 77;
	unsigned at = 0, channel = 0, wrong, places = 0;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	p.vertexFunction = bounds_function(t, kReadOnly, @"ro_vertex");
	p.fragmentFunction = bounds_function(t, kReadOnly, @"ro_fragment");
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Uint;
	if (p.vertexFunction == nil || p.fragmentFunction == nil || (compute = bounds_compute(t, kReadOnly, @"ro_compute")) == nil ||
	    (writer = bounds_compute(t, kReadOnly, @"ro_writer")) == nil || (colour = bounds_compute(t, kReadOnly, @"ro_colour")) == nil) {
		return;
	}
	if ((draw = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		[t fail:@"the pipeline: %@", error.localizedDescription];
		return;
	}
	queue = [g_device newCommandQueue];
	for (unsigned i = 0; i < 3; i++) {
		buffers[i] = [g_device newBufferWithLength:lengths[i] options:MTLResourceStorageModeShared];
	}
	for (unsigned i = 0; i < RO_ROUNDS; i++) {
		images[i] = bounds_texture(MTLPixelFormatRGBA32Uint, RO_SIDE, RO_SIDE,
		    MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead);
	}

	/* every place, the processor writing all three buffers again before each; a part ends at its first fault */
	for (unsigned run = 0; run < 6; run++) {
		const unsigned part = run / 2, way = run % 2;
		id<MTLBuffer> three[3] = { buffers[0], buffers[1], buffers[2] };

		if (part == 1) {
			three[1] = [g_device newBufferWithLength:510 options:MTLResourceStorageModeShared];
			three[2] = [g_device newBufferWithLength:255 options:MTLResourceStorageModeShared];
		}
		for (unsigned place = 0; place < 64; place += 4, places++) {
			/* (a number of two bytes may lie at 2, one of a single byte anywhere) */
			const NSUInteger offsets[3] = { place, place + (part == 2 ? 2 : 0), place + (part == 2 ? 1 + place / 4 % 3 : 0) };
			const uint32_t count[4] = { (uint32_t)(three[0].length - offsets[0]) / 4, (uint32_t)(three[1].length - offsets[1]) / 2,
				(uint32_t)(three[2].length - offsets[2]), 0 };

			for (unsigned i = 0; i < 3; i++) {
				for (NSUInteger n = 0; n < three[i].length; n++) {
					((uint8_t *)three[i].contents)[n] = (uint8_t)bounds_random(&seed);
				}
			}
			commands = [queue commandBuffer];
			ro_draw(commands, way == 1 ? draw : nil, compute, images[0], three, offsets, count);
			if (!finish(commands, &problem)) {
				[faults addObject:[NSString stringWithFormat:@"%@, %@, at %lu, %lu and %lu: %@", parts[part], ways[way],
				    (unsigned long)offsets[0], (unsigned long)offsets[1], (unsigned long)offsets[2], problem]];
				break;
			}
			wrong = ro_wrong(images[0], (const uint32_t *)((const uint8_t *)three[0].contents + offsets[0]),
			    (const uint8_t *)three[1].contents + offsets[1], (const uint8_t *)three[2].contents + offsets[2], count, &at, &channel);
			if (wrong != 0) {
				[faults addObject:[NSString stringWithFormat:@"%@, %@, at %lu, %lu and %lu: %u of %u numbers wrong, the first a %@ at texel %u",
				    parts[part], ways[way], (unsigned long)offsets[0], (unsigned long)offsets[1], (unsigned long)offsets[2], wrong,
				    RO_TEXELS * 4, channels[channel], at]];
				break;
			}
		}
	}

	/* the GPU writing the numbers and reading them at once, 24 times in one command buffer */
	{
		const NSUInteger offsets[3] = { 0, 0, 0 };
		const uint32_t count[4] = { RO_TEXELS, (uint32_t)lengths[1] / 2, (uint32_t)lengths[2], 0 };
		static uint32_t words[RO_TEXELS];

		keys = [g_device newBufferWithLength:RO_ROUNDS * 256 options:MTLResourceStorageModeShared];
		commands = [queue commandBuffer];
		for (unsigned round = 0; round < RO_ROUNDS; round++) {
			id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];

			*(uint32_t *)((uint8_t *)keys.contents + round * 256) = (round + 1) * 0x01234567u;
			[e setComputePipelineState:writer];
			[e setBuffer:buffers[0] offset:0 atIndex:0];
			[e setBuffer:keys offset:round * 256 atIndex:1];
			[e dispatchThreadgroups:MTLSizeMake(RO_TEXELS / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
			[e endEncoding];
			ro_draw(commands, round % 2 ? draw : nil, compute, images[round], buffers, offsets, count);
		}
		BOOL ended = finish(commands, &problem);

		if (!ended) {
			[faults addObject:[NSString stringWithFormat:@"written and read %u times in one command buffer: %@", RO_ROUNDS, problem]];
		}
		for (unsigned round = 0; ended && round < RO_ROUNDS; round++) {
			for (uint32_t n = 0; n < RO_TEXELS; n++) {
				words[n] = n * 2654435761u ^ (round + 1) * 0x01234567u;
			}
			wrong = ro_wrong(images[round], words, buffers[1].contents, buffers[2].contents, count, &at, &channel);
			if (wrong != 0) {
				[faults addObject:[NSString stringWithFormat:@"round %u, %@ right after the GPU wrote the numbers: %u of %u wrong, the "
				    "first a %@ at texel %u", round + 1, ways[round % 2], wrong, RO_TEXELS * 4, channels[channel], at]];
				break;
			}
		}
	}

	/* next to an output of its own, one that is a shared surface, and one from the numbers' own heap */
	for (unsigned kind = 0; kind < 3; kind++) {
		static NSString *const kinds[] = { @"a texture of its own", @"a shared surface", @"a texture from the numbers' own heap" };
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:RO_SIDE
		    height:RO_SIDE mipmapped:NO];
		static uint8_t got[RO_SIDE][RO_SIDE][4];
		CVPixelBufferRef pixels = NULL;
		id<MTLBuffer> numbers = buffers[0];
		id<MTLTexture> image = nil;
		id<MTLHeap> heap = nil;
		id<MTLComputeCommandEncoder> e;
		BOOL ok;

		d.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
		d.storageMode = MTLStorageModeShared;
		if (kind == 0) {
			image = [g_device newTextureWithDescriptor:d];
		} else if (kind == 1) {
			NSDictionary *how = @{ (id)kCVPixelBufferIOSurfacePropertiesKey : @{}, (id)kCVPixelBufferMetalCompatibilityKey : @YES };

			if (CVPixelBufferCreate(NULL, RO_SIDE, RO_SIDE, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)how, &pixels) == 0) {
				image = [g_device newTextureWithDescriptor:d iosurface:CVPixelBufferGetIOSurface(pixels) plane:0];
			}
		} else {
			MTLHeapDescriptor *hd = [MTLHeapDescriptor new];

			hd.size = 1 << 20;
			hd.storageMode = MTLStorageModeShared;
			heap = [g_device newHeapWithDescriptor:hd];
			numbers = [heap newBufferWithLength:lengths[0] options:MTLResourceStorageModeShared];
			image = [heap newTextureWithDescriptor:d];
		}
		if (image == nil || numbers == nil) {
			CVPixelBufferRelease(pixels);
			[faults addObject:[NSString stringWithFormat:@"could not make %@", kinds[kind]]];
			continue;
		}
		for (NSUInteger n = 0; n < lengths[0]; n++) {
			((uint8_t *)numbers.contents)[n] = (uint8_t)bounds_random(&seed);
		}
		commands = [queue commandBuffer];
		e = [commands computeCommandEncoder];
		[e setComputePipelineState:colour];
		[e setBuffer:numbers offset:0 atIndex:0];
		[e setTexture:image atIndex:0];
		[e dispatchThreadgroups:MTLSizeMake(RO_SIDE / 8, RO_SIDE / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		[e endEncoding];
		ok = finish(commands, &problem);
		memset(got, 0, sizeof(got));
		[image getBytes:got bytesPerRow:sizeof(got[0]) fromRegion:MTLRegionMake2D(0, 0, RO_SIDE, RO_SIDE) mipmapLevel:0];
		CVPixelBufferRelease(pixels);
		if (!ok) {
			[faults addObject:[NSString stringWithFormat:@"read into %@: %@", kinds[kind], problem]];
			continue;
		}
		for (unsigned n = 0; n < RO_TEXELS; n++) {
			const uint8_t *v = (const uint8_t *)numbers.contents + 4 * n, *g = got[n / RO_SIDE][n % RO_SIDE];

			if (g[2] != v[0] || g[1] != v[1] || g[0] != v[2] || g[3] != v[3]) {
				[faults addObject:[NSString stringWithFormat:@"read into %@: texel %u is %u %u %u %u, not %u %u %u %u", kinds[kind], n,
				    g[2], g[1], g[0], g[3], v[0], v[1], v[2], v[3]]];
				break;
			}
		}
	}
	if (faults.count != 0) {
		[t fail:@"%lu of 10 parts wrong -- %@", (unsigned long)faults.count, [faults componentsJoinedByString:@"; "]];
	} else {
		[t pass:@"uint, ushort and uchar %u times up to the last byte, %u times right after the GPU wrote them, and into three kinds "
		    "of output", places, RO_ROUNDS];
	}
}
/*
 * Numbers of two and one byte written into device buffers that begin anywhere: each changes its own bytes and no other, also
 * where several threads write into one word at the same moment, and a number read and written back in one statement.
 */
static NSString *const kWriteNarrow =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "kernel void narrow_write(device ushort *h [[buffer(0)]], device uchar *b [[buffer(1)]], constant uint4 &c [[buffer(2)]],\n"
    "    uint n [[thread_position_in_grid]]) {\n"
    "    if (n < c.x) h[n] = ushort(n * 40503u ^ c.z);\n"
    "    if (n < c.y) b[n] = uchar(n * 151u ^ (c.z >> 3));\n"
    "}\n"
    "kernel void narrow_add(device ushort *h [[buffer(0)]], device uchar *b [[buffer(1)]], constant uint4 &c [[buffer(2)]],\n"
    "    uint n [[thread_position_in_grid]]) {\n"
    "    if (n < c.x) h[n] += ushort(c.w);\n"
    "    if (n < c.y) b[n] += uchar(c.w);\n"
    "}\n";

static void
test_write_narrow(MetalTest *t)
{
	enum { NARROW_BYTES = 640 };
	static uint8_t want[2][NARROW_BYTES];
	id<MTLComputePipelineState> write, add;
	id<MTLBuffer> buffers[2];
	id<MTLCommandQueue> queue;
	uint32_t seed = 31;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((write = bounds_compute(t, kWriteNarrow, @"narrow_write")) == nil || (add = bounds_compute(t, kWriteNarrow, @"narrow_add")) == nil) {
		return;
	}
	queue = [g_device newCommandQueue];
	for (unsigned place = 0; place < 16; place++) {
		/* (they end at the buffer's last byte once, and inside a word most times) */
		const NSUInteger offsets[2] = { 2 * place, place };
		const uint32_t c[4] = { place == 7 ? (NARROW_BYTES - 14) / 2 : 200 + place, place == 7 ? NARROW_BYTES - 7 : 330 + place, bounds_random(&seed), 77 + place };
		NSString *problem = nil;

		for (unsigned i = 0; i < 2; i++) {
			buffers[i] = [g_device newBufferWithLength:NARROW_BYTES options:MTLResourceStorageModeShared];
			for (unsigned n = 0; n < NARROW_BYTES; n++) {
				want[i][n] = ((uint8_t *)buffers[i].contents)[n] = (uint8_t)bounds_random(&seed);
			}
		}
		for (uint32_t n = 0; n < c[0]; n++) {
			uint16_t v = (uint16_t)((n * 40503u ^ c[2]) + c[3]);

			memcpy(want[0] + offsets[0] + 2 * n, &v, 2);
		}
		for (uint32_t n = 0; n < c[1]; n++) {
			want[1][offsets[1] + n] = (uint8_t)((n * 151u ^ c[2] >> 3) + c[3]);
		}
		id<MTLCommandBuffer> commands = [queue commandBuffer];
		for (unsigned pass = 0; pass < 2; pass++) {
			id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];

			[e setComputePipelineState:pass ? add : write];
			[e setBuffer:buffers[0] offset:offsets[0] atIndex:0];
			[e setBuffer:buffers[1] offset:offsets[1] atIndex:1];
			[e setBytes:c length:sizeof(c) atIndex:2];
			[e dispatchThreadgroups:MTLSizeMake(NARROW_BYTES / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
			[e endEncoding];
		}
		if (!finish(commands, &problem)) {
			[t fail:@"ushorts at %lu and uchars at %lu: %@", (unsigned long)offsets[0], (unsigned long)offsets[1], problem];
			return;
		}
		for (unsigned i = 0; i < 2; i++) {
			const uint8_t *got = buffers[i].contents;

			for (unsigned n = 0; n < NARROW_BYTES; n++) {
				if (got[n] != want[i][n]) {
					BOOL inside = n >= offsets[i] && n < offsets[i] + (i ? c[1] : 2 * c[0]);

					[t fail:@"%@ at %lu: byte %u, %@, is %u, not %u", i ? @"uchars" : @"ushorts", (unsigned long)offsets[i], n,
					    inside ? @"written" : @"a neighbour", got[n], want[i][n]];
					return;
				}
			}
		}
	}
	[t pass:@"ushorts and uchars written and added to at 16 places each, every byte of both buffers right, the neighbours' too"];
}
/* A vertex descriptor with everything in it: 31 attributes from 31 buffers, each at another place of another stride. */
static void
test_bounds_vertex(MetalTest *t)
{
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLBuffer> buffers[31];
	NSUInteger offsets[31] = { 0 };
	id<MTLRenderPipelineState> pipe;
	id<MTLCommandBuffer> buffer;
	id<MTLRenderCommandEncoder> e;
	id<MTLTexture> target;
	NSError *error = nil;
	NSString *problem = nil;
	float want = 0, got[16] = { 0 };

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	target = bounds_texture(MTLPixelFormatR32Float, 4, 4, MTLTextureUsageRenderTarget);
	p.vertexFunction = bounds_function(t, kBoundsVertex, @"bounds_v");
	p.fragmentFunction = bounds_function(t, kBoundsVertex, @"bounds_f");
	if (p.vertexFunction == nil || p.fragmentFunction == nil) {
		return;
	}
	p.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
	for (NSUInteger i = 0; i < 31; i++) {
		NSUInteger stride = 4 * (i + 1), at = 4 * (i / 2);

		p.vertexDescriptor.attributes[i].format = MTLVertexFormatFloat;
		p.vertexDescriptor.attributes[i].bufferIndex = i;
		p.vertexDescriptor.attributes[i].offset = at;
		p.vertexDescriptor.layouts[i].stride = stride;
		/* (three vertices of one instance: every third buffer steps by the instance, so its first is read by all) */
		p.vertexDescriptor.layouts[i].stepFunction = i % 3 == 2 ? MTLVertexStepFunctionPerInstance :
		    MTLVertexStepFunctionPerVertex;
		p.vertexDescriptor.layouts[i].stepRate = 1;
		/* (exactly as long as three vertices read) */
		buffers[i] = [g_device newBufferWithLength:stride * 3 options:MTLResourceStorageModeShared];
		for (NSUInteger v = 0; v < 3; v++) {
			((float *)buffers[i].contents)[(stride * v + at) / 4] = (float)(i + 2);
		}
		want += (float)((i + 2) * (i + 1));
	}
	if ((pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		[t fail:@"the pipeline with 31 attributes from 31 buffers: %@", error.localizedDescription];
		return;
	}
	pass.colorAttachments[0].texture = target;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	buffer = [[g_device newCommandQueue] commandBuffer];
	e = [buffer renderCommandEncoderWithDescriptor:pass];
	[e setRenderPipelineState:pipe];
	[e setVertexBuffers:buffers offsets:offsets withRange:NSMakeRange(0, 31)];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[target getBytes:got bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0];
	for (unsigned i = 0; i < 16; i++) {
		if (fabsf(got[i] - want) > 0.01f) {
			[t fail:@"pixel %u is %.2f, %.2f wanted", i, got[i], want];
			return;
		}
	}
	[t pass:@"31 attributes from 31 buffers of 31 strides, sum %.0f in every pixel", want];
}

/*
 * Eight colour targets, their pass descriptor copied and changed two thousand times on the way (the game that was closed
 * was copying one), and a pass encoded from every hundredth copy.
 */
static void
test_bounds_targets(MetalTest *t)
{
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLCommandQueue> queue;
	id<MTLRenderPipelineState> pipe;
	id<MTLTexture> targets[8];
	NSError *error = nil;
	NSString *problem = nil;
	unsigned drawn = 0;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	queue = [g_device newCommandQueue];
	p.vertexFunction = bounds_function(t, kBoundsTargets, @"bounds_tv");
	p.fragmentFunction = bounds_function(t, kBoundsTargets, @"bounds_tf");
	if (p.vertexFunction == nil || p.fragmentFunction == nil) {
		return;
	}
	for (NSUInteger i = 0; i < 8; i++) {
		p.colorAttachments[i].pixelFormat = MTLPixelFormatRGBA8Unorm;
		targets[i] = bounds_texture(MTLPixelFormatRGBA8Unorm, 8, 8, MTLTextureUsageRenderTarget);
		pass.colorAttachments[i].texture = targets[i];
		pass.colorAttachments[i].loadAction = MTLLoadActionClear;
		pass.colorAttachments[i].storeAction = MTLStoreActionStore;
	}
	if ((pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		[t fail:@"the pipeline of eight targets: %@", error.localizedDescription];
		return;
	}
	for (unsigned round = 0; round < 2000; round++) {
		@autoreleasepool {
			MTLRenderPassDescriptor *copy = [pass copy];
			simd_float4 colours[8];
			id<MTLCommandBuffer> buffer;
			id<MTLRenderCommandEncoder> e;

			for (NSUInteger i = 0; i < 8; i++) {
				copy.colorAttachments[i].clearColor = MTLClearColorMake(1, 0, 1, 1);
				colours[i] = simd_make_float4(i / 8.0f, (round % 256) / 255.0f, 1 - i / 8.0f, 1);
			}
			if (round % 100 != 99) {
				continue;
			}
			buffer = [queue commandBuffer];
			e = [buffer renderCommandEncoderWithDescriptor:copy];
			[e setRenderPipelineState:pipe];
			[e setFragmentBytes:colours length:sizeof(colours) atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[e endEncoding];
			if (!finish(buffer, &problem)) {
				[t fail:@"round %u: %@", round, problem];
				return;
			}
			drawn++;
			for (NSUInteger i = 0; i < 8; i++) {
				uint8_t got[8 * 8 * 4];

				[targets[i] getBytes:got bytesPerRow:32 fromRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0];
				for (unsigned k = 0; k < sizeof(got); k++) {
					int want = (int)lrintf(colours[i][k % 4] * 255);

					if (abs((int)got[k] - want) > 1) {
						[t fail:@"round %u, target %lu, byte %u: %u, %d wanted", round, (unsigned long)i, k, got[k], want];
						return;
					}
				}
			}
		}
	}
	[t pass:@"2,000 copies of a pass descriptor with eight targets, %u of them drawn with", drawn];
}

/* bytes for one level of a format: a block's size, and how many pixels it is wide and high */
struct bounds_format {
	MTLPixelFormat format;
	const char *name;
	uint8_t bytes, width, height;
};

static const struct bounds_format bounds_formats[] = {
	{ MTLPixelFormatR8Unorm, "R8", 1, 1, 1 }, { MTLPixelFormatRG8Unorm, "RG8", 2, 1, 1 },
	{ MTLPixelFormatB5G6R5Unorm, "B5G6R5", 2, 1, 1 }, { MTLPixelFormatRGBA8Unorm, "RGBA8", 4, 1, 1 },
	{ MTLPixelFormatBGRA8Unorm, "BGRA8", 4, 1, 1 }, { MTLPixelFormatRGB10A2Unorm, "RGB10A2", 4, 1, 1 },
	{ MTLPixelFormatR32Float, "R32F", 4, 1, 1 }, { MTLPixelFormatRGBA16Float, "RGBA16F", 8, 1, 1 },
	{ MTLPixelFormatRGBA32Float, "RGBA32F", 16, 1, 1 }, { MTLPixelFormatEAC_R11Unorm, "EAC_R11", 8, 4, 4 },
	{ MTLPixelFormatETC2_RGB8, "ETC2_RGB8", 8, 4, 4 }, { MTLPixelFormatEAC_RGBA8, "ETC2_RGBA8", 16, 4, 4 },
	{ MTLPixelFormatASTC_4x4_LDR, "ASTC 4x4", 16, 4, 4 }, { MTLPixelFormatASTC_5x5_LDR, "ASTC 5x5", 16, 5, 5 },
	{ MTLPixelFormatASTC_8x5_LDR, "ASTC 8x5", 16, 8, 5 }, { MTLPixelFormatASTC_10x6_LDR, "ASTC 10x6", 16, 10, 6 },
	{ MTLPixelFormatASTC_12x12_LDR, "ASTC 12x12", 16, 12, 12 },
};

/* One texture: every level of every slice written from a block of exactly its size and read back into one with a margin
 * of known bytes on both sides. nil: as it should be. */
static NSString *
bounds_region(const struct bounds_format *f, MTLTextureType type, uint32_t *seed, unsigned *levels)
{
	enum { MARGIN = 64 };
	MTLTextureDescriptor *d = [MTLTextureDescriptor new];
	NSUInteger faces = type == MTLTextureTypeCube ? 6 : type == MTLTextureType2DArray ? 3 : 1;
	id<MTLTexture> texture;

	d.textureType = type;
	d.pixelFormat = f->format;
	/* (sides that are no multiple of any block) */
	d.width = 37;
	d.height = type == MTLTextureTypeCube ? 37 : 23;
	d.depth = type == MTLTextureType3D ? 5 : 1;
	d.arrayLength = type == MTLTextureType2DArray ? 3 : 1;
	d.mipmapLevelCount = 6;
	d.usage = MTLTextureUsageShaderRead;
	d.storageMode = MTLStorageModeShared;
	if ((texture = [g_device newTextureWithDescriptor:d]) == nil) {
		return @"no texture";
	}
	for (NSUInteger face = 0; face < faces; face++) {
		for (NSUInteger level = 0; level < d.mipmapLevelCount; level++) {
			NSUInteger w = MAX(d.width >> level, 1), h = MAX(d.height >> level, 1), z = MAX(d.depth >> level, 1);
			NSUInteger row = (w + f->width - 1) / f->width * f->bytes, rows = (h + f->height - 1) / f->height;
			NSUInteger size = row * rows * z;
			MTLRegion region = MTLRegionMake3D(0, 0, 0, w, h, z);
			uint8_t *in = malloc(size), *out = malloc(size + 2 * MARGIN);
			NSString *problem = nil;

			for (NSUInteger i = 0; i < size; i++) {
				in[i] = (uint8_t)bounds_random(seed);
			}
			/* (a float's bytes left out of the infinities and what is no number: a conversion may change those) */
			if (f->format == MTLPixelFormatRGBA16Float || f->format == MTLPixelFormatRGBA32Float ||
			    f->format == MTLPixelFormatR32Float) {
				NSUInteger step = f->format == MTLPixelFormatRGBA16Float ? 2 : 4;

				for (NSUInteger i = step - 1; i < size; i += step) {
					in[i] = (uint8_t)(0x30 + in[i] % 0x10);
				}
			}
			memset(out, 0xa5, size + 2 * MARGIN);
			[texture replaceRegion:region mipmapLevel:level slice:face withBytes:in bytesPerRow:row
			    bytesPerImage:type == MTLTextureType3D ? row * rows : 0];
			[texture getBytes:out + MARGIN bytesPerRow:row bytesPerImage:type == MTLTextureType3D ? row * rows : 0
			    fromRegion:region mipmapLevel:level slice:face];
			for (NSUInteger i = 0; i < MARGIN && problem == nil; i++) {
				if (out[i] != 0xa5 || out[MARGIN + size + i] != 0xa5) {
					problem = [NSString stringWithFormat:@"getBytes wrote %@ what it was asked for",
					    out[i] != 0xa5 ? @"before" : @"past"];
				}
			}
			if (problem == nil && memcmp(in, out + MARGIN, size) != 0) {
				problem = @"other bytes came back";
			}
			free(in);
			free(out);
			if (problem != nil) {
				return [NSString stringWithFormat:@"%s %@ %lux%lux%lu, level %lu, slice %lu: %@", f->name,
				    type == MTLTextureTypeCube ? @"cube" : type == MTLTextureType3D ? @"3D" :
				    type == MTLTextureType2DArray ? @"array" : @"2D", (unsigned long)w, (unsigned long)h, (unsigned long)z,
				    (unsigned long)level, (unsigned long)face, problem];
			}
			(*levels)++;
		}
	}
	return nil;
}

/* replaceRegion and getBytes down to the smallest level of plain and compressed textures of each type */
static void
test_bounds_regions(MetalTest *t)
{
	static const MTLTextureType types[] = { MTLTextureType2D, MTLTextureType2DArray, MTLTextureTypeCube, MTLTextureType3D };
	unsigned levels = 0, bad = 0;
	uint32_t seed = 3;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	for (size_t i = 0; i < sizeof(bounds_formats) / sizeof(bounds_formats[0]); i++) {
		for (size_t k = 0; k < sizeof(types) / sizeof(types[0]); k++) {
			NSString *problem;

			/* (no 3D texture of a compressed format before Apple3) */
			if (types[k] == MTLTextureType3D && bounds_formats[i].width > 1) {
				continue;
			}
			@autoreleasepool {
				problem = bounds_region(&bounds_formats[i], types[k], &seed, &levels);
			}
			if (problem != nil && bad++ < 40) {
				[t note:@"%@", problem];
			}
		}
	}
	if (bad != 0) {
		[t fail:@"%u textures wrong", bad];
	} else {
		[t pass:@"%zu formats, %u levels written and read back to the byte, nothing beside them touched",
		    sizeof(bounds_formats) / sizeof(bounds_formats[0]), levels];
	}
}

/* Copies between buffers and textures of odd sizes at odd places: what was asked for arrives, the bytes around stay. */
static void
test_bounds_blits(MetalTest *t)
{
	enum { SIZE = 32768, ROUNDS = 96 };
	id<MTLCommandQueue> queue;
	id<MTLBuffer> in, out;
	id<MTLTexture> texture;
	uint32_t seed = 5;
	uint8_t *want;
	NSString *problem = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	queue = [g_device newCommandQueue];
	in = [g_device newBufferWithLength:SIZE options:MTLResourceStorageModeShared];
	out = [g_device newBufferWithLength:SIZE options:MTLResourceStorageModeShared];
	texture = bounds_texture(MTLPixelFormatRGBA8Unorm, 64, 64, MTLTextureUsageShaderRead);
	want = malloc(SIZE);
	for (unsigned i = 0; i < SIZE; i++) {
		((uint8_t *)in.contents)[i] = (uint8_t)bounds_random(&seed);
	}
	for (unsigned round = 0; round < ROUNDS && problem == nil; round++) {
		@autoreleasepool {
			NSUInteger w = 1 + bounds_random(&seed) % 40, h = 1 + bounds_random(&seed) % 20;
			NSUInteger x = bounds_random(&seed) % (64 - w), y = bounds_random(&seed) % (64 - h);
			NSUInteger row = 256, from = 4 * (bounds_random(&seed) % 1000), to = 4 * (bounds_random(&seed) % 1000);
			NSUInteger size = 1 + bounds_random(&seed) % 900, a = bounds_random(&seed) % 4000, b = 20000 + bounds_random(&seed) % 4000;
			id<MTLCommandBuffer> buffer = [queue commandBuffer];
			id<MTLBlitCommandEncoder> e = [buffer blitCommandEncoder];

			memset(out.contents, 0x5a, SIZE);
			memset(want, 0x5a, SIZE);
			[e copyFromBuffer:in sourceOffset:from sourceBytesPerRow:row sourceBytesPerImage:row * h sourceSize:MTLSizeMake(w, h, 1)
			    toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(x, y, 0)];
			[e copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x, y, 0) sourceSize:MTLSizeMake(w, h, 1)
			    toBuffer:out destinationOffset:to destinationBytesPerRow:row destinationBytesPerImage:row * h];
			[e copyFromBuffer:in sourceOffset:a toBuffer:out destinationOffset:b size:size];
			[e fillBuffer:out range:NSMakeRange(b + size + 4, 1 + size % 60) value:(uint8_t)round];
			[e endEncoding];
			for (NSUInteger k = 0; k < h; k++) {
				memcpy(want + to + k * row, (uint8_t *)in.contents + from + k * row, w * 4);
			}
			memcpy(want + b, (uint8_t *)in.contents + a, size);
			memset(want + b + size + 4, (int)round, 1 + size % 60);
			if (!finish(buffer, &problem)) {
				break;
			}
			for (unsigned i = 0; i < SIZE; i++) {
				if (want[i] != ((uint8_t *)out.contents)[i]) {
					problem = [NSString stringWithFormat:@"round %u (%lux%lu at %lu,%lu to byte %lu; %lu bytes to %lu): byte %u is "
					    "%02x, %02x wanted", round, (unsigned long)w, (unsigned long)h, (unsigned long)x, (unsigned long)y,
					    (unsigned long)to, (unsigned long)size, (unsigned long)b, i, ((uint8_t *)out.contents)[i], want[i]];
					break;
				}
			}
		}
	}
	free(want);
	if (problem != nil) {
		[t fail:@"%@", problem];
	} else {
		[t pass:@"%d rounds of four copies at odd places, every byte of the destination as it should be", ROUNDS];
	}
}

/* Draws with a first vertex, a base vertex, a base instance and an index offset, in both index sizes: each pixel says
 * which vertex and which instance drew it. */
static void
test_bounds_draws(MetalTest *t)
{
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	static const uint32_t instances[] = { 1, 2, 7, 300 };
	static const uint32_t bases[] = { 0, 1, 255, 5000 };
	id<MTLRenderPipelineState> pipe;
	id<MTLCommandQueue> queue;
	id<MTLTexture> target;
	id<MTLBuffer> indices;
	NSError *error = nil;
	NSString *problem = nil;
	unsigned done = 0;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	queue = [g_device newCommandQueue];
	target = bounds_texture(MTLPixelFormatR32Uint, 4, 4, MTLTextureUsageRenderTarget);
	p.vertexFunction = bounds_function(t, kBoundsDraws, @"bounds_dv");
	p.fragmentFunction = bounds_function(t, kBoundsDraws, @"bounds_df");
	if (p.vertexFunction == nil || p.fragmentFunction == nil) {
		return;
	}
	p.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
	if ((pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		[t fail:@"the pipeline: %@", error.localizedDescription];
		return;
	}
	pass.colorAttachments[0].texture = target;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(77, 0, 0, 0);
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	for (unsigned i = 0; i < 4; i++) {
		for (unsigned b = 0; b < 4; b++) {
			for (unsigned way = 0; way < 3; way++) {
				@autoreleasepool {
					uint32_t base = bases[b], baseInstance = bases[(b + i) % 4], got[16] = { 0 };
					/* (the last instance is the one that stays; flat: from the triangle's first vertex) */
					uint32_t want = (baseInstance + instances[i] - 1) * 65536 + base;
					id<MTLCommandBuffer> buffer = [queue commandBuffer];
					id<MTLRenderCommandEncoder> e = [buffer renderCommandEncoderWithDescriptor:pass];

					[e setRenderPipelineState:pipe];
					[e setVertexBytes:&base length:4 atIndex:0];
					if (way == 0) {
						[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:base vertexCount:3 instanceCount:instances[i]
						    baseInstance:baseInstance];
					} else {
						/* (exactly three indices after the offset, the buffer's end right behind them) */
						NSUInteger at = 12, size = way == 1 ? 2 : 4;

						indices = [g_device newBufferWithLength:at + 3 * size options:MTLResourceStorageModeShared];
						for (uint32_t k = 0; k < 3; k++) {
							if (way == 1) {
								((uint16_t *)((uint8_t *)indices.contents + at))[k] = (uint16_t)k;
							} else {
								((uint32_t *)((uint8_t *)indices.contents + at))[k] = k;
							}
						}
						[e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3
						    indexType:way == 1 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32 indexBuffer:indices indexBufferOffset:at
						    instanceCount:instances[i] baseVertex:(NSInteger)base baseInstance:baseInstance];
					}
					[e endEncoding];
					if (!finish(buffer, &problem)) {
						[t fail:@"%@", problem];
						return;
					}
					[target getBytes:got bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0];
					for (unsigned k = 0; k < 16; k++) {
						if (got[k] != want) {
							[t fail:@"%u instances from %u, vertex base %u, %s: pixel %u is instance %u vertex %u, %u and %u wanted",
							    instances[i], baseInstance, base, way == 0 ? "no indices" : way == 1 ? "16-bit" : "32-bit", k,
							    got[k] >> 16, got[k] & 0xffff, want >> 16, want & 0xffff];
							return;
						}
					}
					done++;
				}
			}
		}
	}
	[t pass:@"%u draws, each pixel from the vertex and the instance asked for", done];
}

/* Labels of no, one, 255 and 5,000 letters, some outside ASCII, on everything that takes one, and debug groups 64 deep */
static void
test_bounds_labels(MetalTest *t)
{
	NSArray<NSString *> *labels = @[ @"", @"x", [@"" stringByPaddingToLength:255 withString:@"abc" startingAtIndex:0],
	    [@"" stringByPaddingToLength:5000 withString:@"山手線" startingAtIndex:0], @"\U0001F683 100% %s %n %@" ];
	id<MTLCommandQueue> queue;
	NSString *problem = nil;
	unsigned objects = 0;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	queue = [g_device newCommandQueue];
	for (unsigned round = 0; round < 20; round++) {
		@autoreleasepool {
			NSString *label = labels[round % labels.count];
			id<MTLBuffer> b = [g_device newBufferWithLength:16 options:MTLResourceStorageModeShared];
			id<MTLTexture> x = bounds_texture(MTLPixelFormatRGBA8Unorm, 4, 4, MTLTextureUsageShaderRead);
			id<MTLFence> fence = [g_device newFence];
			id<MTLEvent> event = [g_device newEvent];
			id<MTLCommandBuffer> buffer = [queue commandBuffer];
			id<MTLBlitCommandEncoder> e;

			queue.label = label;
			buffer.label = label;
			[buffer pushDebugGroup:label];
			e = [buffer blitCommandEncoder];
			for (id object in @[ b, x, fence, event, e ]) {
				[object setLabel:label];
				if (![[object label] isEqualToString:label]) {
					[t fail:@"%@ does not give back a label of %lu letters", NSStringFromClass([object class]),
					    (unsigned long)label.length];
					[e endEncoding];
					[buffer popDebugGroup];
					return;
				}
				objects++;
			}
			[b addDebugMarker:label range:NSMakeRange(0, 16)];
			for (unsigned i = 0; i < 64; i++) {
				[e pushDebugGroup:label];
				[e insertDebugSignpost:label];
			}
			[e fillBuffer:b range:NSMakeRange(0, 16) value:0x42];
			for (unsigned i = 0; i < 64; i++) {
				[e popDebugGroup];
			}
			[e endEncoding];
			[buffer popDebugGroup];
			[b removeAllDebugMarkers];
			if (!finish(buffer, &problem)) {
				[t fail:@"%@", problem];
				return;
			}
			if (((uint8_t *)b.contents)[15] != 0x42) {
				[t fail:@"the fill between the groups did not happen"];
				return;
			}
		}
	}
	[t pass:@"%u objects gave their labels back, groups 64 deep", objects];
}

/* Four threads, each making and letting go of every kind of small object while its own work runs on the GPU */
static void
test_bounds_churn(MetalTest *t)
{
	enum { THREADS = 4, ROUNDS = 250 };
	__block atomic_uint made = 0, wrong = 0;
	__block NSString *first = nil;
	NSObject *lock = [NSObject new];

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	dispatch_apply(THREADS, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t thread) {
		id<MTLCommandQueue> queue = [g_device newCommandQueue];
		uint32_t seed = (uint32_t)thread * 77 + 9;

		for (unsigned round = 0; round < ROUNDS && atomic_load(&wrong) == 0; round++) {
			@autoreleasepool {
				NSUInteger size = 4 * (1 + bounds_random(&seed) % 700);
				uint8_t value = (uint8_t)bounds_random(&seed);
				id<MTLBuffer> b = [g_device newBufferWithLength:size options:MTLResourceStorageModeShared];
				id<MTLBuffer> c = [g_device newBufferWithLength:size options:MTLResourceStorageModeShared];
				id<MTLTexture> x = bounds_texture(round % 2 ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatASTC_4x4_LDR,
				    1 + bounds_random(&seed) % 60, 1 + bounds_random(&seed) % 60, MTLTextureUsageShaderRead);
				MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
				MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
				id<MTLSamplerState> sampler;
				id<MTLDepthStencilState> depth;
				id<MTLTexture> view = [x newTextureViewWithPixelFormat:x.pixelFormat];
				id<MTLCommandBuffer> buffer = [queue commandBuffer];
				id<MTLBlitCommandEncoder> e = [buffer blitCommandEncoder];
				id<MTLFence> fence = [g_device newFence];
				NSString *problem = nil;

				sd.maxAnisotropy = 1 + bounds_random(&seed) % 16;
				sd.lodMaxClamp = (float)(bounds_random(&seed) % 9);
				sampler = [g_device newSamplerStateWithDescriptor:sd];
				dd.depthCompareFunction = bounds_random(&seed) % 8;
				dd.frontFaceStencil.readMask = bounds_random(&seed);
				depth = [g_device newDepthStencilStateWithDescriptor:dd];
				[e fillBuffer:b range:NSMakeRange(0, size) value:value];
				[e updateFence:fence];
				[e endEncoding];
				e = [buffer blitCommandEncoder];
				[e waitForFence:fence];
				[e copyFromBuffer:b sourceOffset:0 toBuffer:c destinationOffset:0 size:size];
				[e endEncoding];
				[buffer addCompletedHandler:^(id<MTLCommandBuffer> done) {
					(void)done;
				}];
				if (sampler == nil || depth == nil || view == nil) {
					problem = @"a sampler, a depth state or a view was refused";
				} else if (finish(buffer, &problem)) {
					const uint8_t *got = c.contents;

					for (NSUInteger i = 0; i < size && problem == nil; i++) {
						if (got[i] != value) {
							problem = [NSString stringWithFormat:@"byte %lu of %lu is %02x, %02x wanted", (unsigned long)i,
							    (unsigned long)size, got[i], value];
						}
					}
				}
				if (problem != nil) {
					atomic_fetch_add(&wrong, 1);
					@synchronized (lock) {
						first = first ?: [NSString stringWithFormat:@"thread %zu, round %u: %@", thread, round, problem];
					}
				}
				atomic_fetch_add(&made, 8);
			}
		}
	});
	if (atomic_load(&wrong) != 0) {
		[t fail:@"%@", first];
	} else {
		[t pass:@"%u objects made and let go by %d threads, each one's copies right", atomic_load(&made), THREADS];
	}
}

/* a pass over the whole of target that samples the two textures */
static BOOL
bounds_sampled(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipe, id<MTLTexture> target, id<MTLTexture> a,
    id<MTLTexture> b, NSString **problem)
{
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	id<MTLCommandBuffer> buffer = [queue commandBuffer];
	id<MTLRenderCommandEncoder> e;

	pass.colorAttachments[0].texture = target;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	e = [buffer renderCommandEncoderWithDescriptor:pass];
	[e setRenderPipelineState:pipe];
	[e setFragmentTexture:a atIndex:0];
	[e setFragmentTexture:b atIndex:1];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	return finish(buffer, problem);
}

/*
 * Textures let go of while the driver has just made others: one is sampled, a multisampled one is made (which a driver
 * may clear by a draw of its own, the sampled ones put aside meanwhile), the sampled one goes, small blocks are taken
 * where its records were, another is sampled and one more multisampled one made. A driver that still counts on the
 * first one's record writes into one of the blocks. The K40 port's did (2027-01-01): one less in the first word of 192
 * bytes, and a game closed by the allocator 14 seconds after its Start.
 */
static void
test_bounds_views(MetalTest *t)
{
	enum { ROUNDS = 60, EACH = 200, SMALLEST = 96, LARGEST = 256, STEP = 16, SIZES = (LARGEST - SMALLEST) / STEP + 1 };
	static uint8_t *blocks[SIZES][EACH];
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	id<MTLCommandQueue> queue;
	id<MTLRenderPipelineState> pipe;
	id<MTLTexture> target, kept;
	NSError *error = nil;
	NSString *problem = nil;
	unsigned long looked = 0;
	unsigned wrong = 0;
	NSString *first = nil;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	queue = [g_device newCommandQueue];
	p.vertexFunction = bounds_function(t, kBoundsViews, @"bounds_vv");
	p.fragmentFunction = bounds_function(t, kBoundsViews, @"bounds_vf");
	if (p.vertexFunction == nil || p.fragmentFunction == nil) {
		return;
	}
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
	if ((pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		[t fail:@"the pipeline: %@", error.localizedDescription];
		return;
	}
	target = bounds_texture(MTLPixelFormatRGBA8Unorm, 8, 8, MTLTextureUsageRenderTarget);
	kept = bounds_texture(MTLPixelFormatRGBA8Unorm, 4, 4, MTLTextureUsageShaderRead);
	{
		uint8_t white[64];

		memset(white, 255, sizeof(white));
		[kept replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:white bytesPerRow:16];
	}
	for (unsigned round = 0; round < ROUNDS && wrong == 0; round++) {
		MTLTextureDescriptor *many = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
		    round % 2 ? MTLPixelFormatDepth32Float : MTLPixelFormatRGBA8Unorm width:32 height:32 mipmapped:NO];
		uint8_t grey = (uint8_t)(round * 4 + 3), texels[64], got[8 * 8 * 4];
		int want = (int)lrintf((grey + 255) / 2.0f);
		id<MTLTexture> made;

		many.textureType = MTLTextureType2DMultisample;
		many.sampleCount = 4;
		many.storageMode = MTLStorageModePrivate;
		many.usage = MTLTextureUsageRenderTarget;
		memset(texels, grey, sizeof(texels));
		@autoreleasepool {
			id<MTLTexture> goes = bounds_texture(MTLPixelFormatRGBA8Unorm, 4, 4, MTLTextureUsageShaderRead);

			[goes replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:texels bytesPerRow:16];
			if (!bounds_sampled(queue, pipe, target, goes, kept, &problem)) {
				[t fail:@"round %u: %@", round, problem];
				return;
			}
			made = [g_device newTextureWithDescriptor:many];
			goes = nil;
		}
		[target getBytes:got bytesPerRow:32 fromRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0];
		if (abs((int)got[0] - want) > 1) {
			[t fail:@"round %u: a pixel of %u, %d wanted", round, got[0], want];
			return;
		}
		for (unsigned size = 0; size < SIZES; size++) {
			for (unsigned i = 0; i < EACH; i++) {
				blocks[size][i] = malloc(SMALLEST + size * STEP);
				if (blocks[size][i] != NULL) {
					memset(blocks[size][i], 0xa5, SMALLEST + size * STEP);
				}
			}
		}
		@autoreleasepool {
			BOOL drawn = bounds_sampled(queue, pipe, target, kept, kept, &problem);

			made = [g_device newTextureWithDescriptor:many];
			for (unsigned size = 0; size < SIZES; size++) {
				for (unsigned i = 0; i < EACH; i++) {
					uint8_t *b = blocks[size][i];
					unsigned bytes = SMALLEST + size * STEP;

					for (unsigned k = 0; b != NULL && k < bytes; k++) {
						if (b[k] != 0xa5) {
							uint32_t word;

							memcpy(&word, b + (k & ~3u), sizeof(word));
							wrong++;
							if (first == nil) {
								first = [NSString stringWithFormat:@"round %u: a block of %u bytes has %08x at %u, a5a5a5a5 "
								    "written", round, bytes, word, k & ~3u];
							}
							break;
						}
					}
					looked += b != NULL;
					free(b);
				}
			}
			if (!drawn) {
				[t fail:@"round %u, the second pass: %@", round, problem];
				return;
			}
		}
		made = nil;
	}
	if (wrong != 0) {
		[t fail:@"%u small blocks written over after a sampled texture was let go; %@", wrong, first];
	} else if (looked == 0) {
		[t fail:@"no block was looked at"];
	} else {
		[t pass:@"%u textures let go of between multisampled ones, %lu small blocks looked at after them, none written over",
		    (unsigned)ROUNDS, looked];
	}
}

/* a colour of its own for every level and slice, of the sixteen steps an ETC2 block keeps; and one block that is that colour */
static void
bounds_colour(unsigned level, unsigned slice, uint8_t step[3])
{
	step[0] = (uint8_t)(1 + (level * 5 + slice) % 14);
	step[1] = (uint8_t)(1 + (level + slice * 3) % 14);
	step[2] = (uint8_t)(1 + (level * 3 + slice * 2 + 7) % 14);
}

static void
bounds_block(MTLPixelFormat format, const uint8_t step[3], uint8_t block[16])
{
	if (format == MTLPixelFormatETC2_RGB8) {
		/* (two halves of one colour in four bits a channel, table 0, every pixel its first entry: two more) */
		const uint8_t etc[8] = { (uint8_t)(step[0] * 17), (uint8_t)(step[1] * 17), (uint8_t)(step[2] * 17) };

		memcpy(block, etc, 8);
	} else if (format == MTLPixelFormatRGBA8Unorm) {
		const uint8_t plain[4] = { (uint8_t)(step[0] * 17), (uint8_t)(step[1] * 17), (uint8_t)(step[2] * 17), 255 };

		memcpy(block, plain, 4);
	} else {
		/* (an ASTC void-extent block: one colour in sixteen bits a channel, whatever the block's size) */
		static const uint8_t start[8] = { 0xfc, 0xfd, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };

		memcpy(block, start, 8);
		for (unsigned c = 0; c < 4; c++) {
			block[8 + 2 * c] = block[9 + 2 * c] = c < 3 ? (uint8_t)(step[c] * 17) : 255;
		}
	}
}

/* nil, or what the GPU sampled wrongly of a texture whose every level and slice has a colour of its own */
static NSString *
bounds_layers(id<MTLCommandQueue> queue, id<MTLComputePipelineState> pipe, const struct bounds_format *f, MTLTextureType type, unsigned *looked)
{
	enum { LEVELS = 5, MOST = LEVELS * 8 };
	MTLTextureDescriptor *d = [MTLTextureDescriptor new];
	id<MTLTexture> texture;
	id<MTLCommandBuffer> buffer;
	id<MTLComputeCommandEncoder> e;
	id<MTLBuffer> out = [g_device newBufferWithLength:MOST * 16 options:MTLResourceStorageModeShared];
	simd_uint2 which[MOST];
	unsigned count = 0;
	NSString *problem = nil;

	d.textureType = type;
	d.pixelFormat = f->format;
	d.width = 40;
	d.height = type == MTLTextureTypeCube ? 40 : 24;
	d.depth = type == MTLTextureType3D ? 8 : 1;
	d.arrayLength = type == MTLTextureType2DArray ? 5 : 1;
	d.mipmapLevelCount = LEVELS;
	d.usage = MTLTextureUsageShaderRead;
	d.storageMode = MTLStorageModeShared;
	if ((texture = [g_device newTextureWithDescriptor:d]) == nil || texture.mipmapLevelCount != LEVELS) {
		return texture == nil ? @"no texture" : [NSString stringWithFormat:@"%lu levels, %d asked for", (unsigned long)texture.mipmapLevelCount, LEVELS];
	}
	for (unsigned level = 0; level < LEVELS; level++) {
		NSUInteger w = MAX(d.width >> level, 1), h = MAX(d.height >> level, 1);
		NSUInteger across = (w + f->width - 1) / f->width, down = (h + f->height - 1) / f->height;
		unsigned slices = type == MTLTextureTypeCube ? 6 : type == MTLTextureType2DArray ? 5 : (unsigned)MAX(d.depth >> level, 1);

		for (unsigned slice = 0; slice < slices; slice++) {
			NSMutableData *bytes = [NSMutableData dataWithLength:across * down * f->bytes];
			uint8_t step[3], block[16] = { 0 };
			BOOL volume = type == MTLTextureType3D;

			bounds_colour(level, slice, step);
			bounds_block(f->format, step, block);
			for (NSUInteger i = 0; i < across * down; i++) {
				memcpy((uint8_t *)bytes.mutableBytes + i * f->bytes, block, f->bytes);
			}
			[texture replaceRegion:MTLRegionMake3D(0, 0, volume ? slice : 0, w, h, 1) mipmapLevel:level slice:volume ? 0 : slice
			    withBytes:bytes.bytes bytesPerRow:across * f->bytes bytesPerImage:volume ? bytes.length : 0];
			which[count++] = simd_make_uint2(level, slice);
		}
	}
	buffer = [queue commandBuffer];
	e = [buffer computeCommandEncoder];
	[e setComputePipelineState:pipe];
	[e setTexture:texture atIndex:0];
	[e setBytes:which length:count * sizeof(which[0]) atIndex:0];
	[e setBuffer:out offset:0 atIndex:1];
	[e dispatchThreadgroups:MTLSizeMake(count, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		return problem;
	}
	for (unsigned i = 0; i < count; i++) {
		const simd_float4 got = ((const simd_float4 *)out.contents)[i];
		uint8_t step[3];

		bounds_colour(which[i].x, which[i].y, step);
		for (unsigned c = 0; c < 3; c++) {
			float want = step[c] * 17 + (f->format == MTLPixelFormatETC2_RGB8 ? 2 : 0);

			if (fabsf(got[c] * 255 - want) > 2) {
				return [NSString stringWithFormat:@"level %u, slice %u: %.0f %.0f %.0f, %u %u %u wanted", which[i].x, which[i].y,
				    got[0] * 255, got[1] * 255, got[2] * 255, step[0] * 17, step[1] * 17, step[2] * 17];
			}
		}
		(*looked)++;
	}
	return nil;
}

/* The levels the GPU makes of a volume: eight planes of one grey each, every plane below the average of two */
static NSString *
bounds_volume_levels(id<MTLCommandQueue> queue)
{
	static const uint8_t grey[8] = { 16, 48, 80, 240, 200, 120, 8, 24 };
	MTLTextureDescriptor *d = [MTLTextureDescriptor new];
	id<MTLTexture> texture;
	id<MTLCommandBuffer> buffer = [queue commandBuffer];
	id<MTLBlitCommandEncoder> e = [buffer blitCommandEncoder];
	float want[8];
	NSString *problem = nil;

	d.textureType = MTLTextureType3D;
	d.pixelFormat = MTLPixelFormatRGBA8Unorm;
	d.width = d.height = 16;
	d.depth = 8;
	d.mipmapLevelCount = 4;
	d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
	d.storageMode = MTLStorageModeShared;
	if ((texture = [g_device newTextureWithDescriptor:d]) == nil) {
		[e endEncoding];
		return @"no texture";
	}
	for (unsigned z = 0; z < 8; z++) {
		uint8_t plane[16 * 16 * 4];

		memset(plane, grey[z], sizeof(plane));
		want[z] = grey[z];
		[texture replaceRegion:MTLRegionMake3D(0, 0, z, 16, 16, 1) mipmapLevel:0 slice:0 withBytes:plane bytesPerRow:64 bytesPerImage:sizeof(plane)];
	}
	[e generateMipmapsForTexture:texture];
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		return problem;
	}
	for (unsigned level = 1; level < 4; level++) {
		for (unsigned z = 0; z < 8u >> level; z++) {
			NSUInteger side = 16 >> level;
			uint8_t got[8 * 8 * 4];

			want[z] = (want[2 * z] + want[2 * z + 1]) / 2;
			[texture getBytes:got bytesPerRow:side * 4 bytesPerImage:side * side * 4 fromRegion:MTLRegionMake3D(0, 0, z, side, side, 1)
			    mipmapLevel:level slice:0];
			for (NSUInteger i = 0; i < side * side * 4; i++) {
				if (fabsf(got[i] - want[z]) > level + 1) {
					return [NSString stringWithFormat:@"level %u, plane %u, byte %lu: %u, %.1f wanted", level, z, (unsigned long)i,
					    got[i], want[z]];
				}
			}
		}
	}
	return nil;
}

/* What a shader samples of each level of each slice: compressed arrays and cubes, volumes with levels */
static void
test_bounds_layers(MetalTest *t)
{
	static const struct { MTLTextureType type; __unsafe_unretained NSString *name, *kernel; } types[] = {
		{ MTLTextureType2DArray, @"array", @"bounds_array" }, { MTLTextureTypeCube, @"cube", @"bounds_cube" },
		{ MTLTextureType3D, @"volume", @"bounds_volume" } };
	static const MTLPixelFormat formats[] = { MTLPixelFormatRGBA8Unorm, MTLPixelFormatETC2_RGB8, MTLPixelFormatASTC_4x4_LDR,
		MTLPixelFormatASTC_8x5_LDR, MTLPixelFormatASTC_12x12_LDR };
	id<MTLCommandQueue> queue;
	unsigned looked = 0, bad = 0;
	NSString *problem;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	queue = [g_device newCommandQueue];
	for (size_t k = 0; k < sizeof(types) / sizeof(types[0]); k++) {
		id<MTLComputePipelineState> pipe = bounds_compute(t, kBoundsLayers, types[k].kernel);

		if (pipe == nil) {
			return;
		}
		for (size_t i = 0; i < sizeof(bounds_formats) / sizeof(bounds_formats[0]); i++) {
			BOOL asked = NO;

			for (size_t n = 0; n < sizeof(formats) / sizeof(formats[0]); n++) {
				asked = asked || formats[n] == bounds_formats[i].format;
			}
			/* (no volume of a compressed format before Apple3) */
			if (!asked || (types[k].type == MTLTextureType3D && bounds_formats[i].width > 1)) {
				continue;
			}
			@autoreleasepool {
				if ((problem = bounds_layers(queue, pipe, &bounds_formats[i], types[k].type, &looked)) != nil) {
					bad++;
					[t note:@"%s %@: %@", bounds_formats[i].name, types[k].name, problem];
				}
			}
		}
	}
	if ((problem = bounds_volume_levels(queue)) != nil) {
		bad++;
		[t note:@"the levels made of a volume: %@", problem];
	}
	if (bad != 0) {
		[t fail:@"%u textures sampled wrongly", bad];
	} else {
		[t pass:@"%u levels of slices sampled, each its own colour; a volume's levels made by the GPU", looked];
	}
}

/*
 * A store action given during the pass (the descriptor says MTLStoreActionUnknown and names a resolve texture): the
 * resolve it asks for is done, from one encoder and from a parallel one whose sub-encoders are finished by then.
 */
static void
test_bounds_late(MetalTest *t)
{
	static const struct { MTLStoreAction action; BOOL parallel; const char *name; } ways[] = {
		{ MTLStoreActionMultisampleResolve, NO, "a resolve" },
		{ MTLStoreActionStoreAndMultisampleResolve, NO, "a store and a resolve" },
		{ MTLStoreActionMultisampleResolve, YES, "a resolve of a parallel pass" },
	};
	MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
	id<MTLCommandQueue> queue;
	id<MTLRenderPipelineState> pipe;
	NSError *error = nil;
	unsigned bad = 0;

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	queue = [g_device newCommandQueue];
	p.vertexFunction = bounds_function(t, kBoundsLate, @"bounds_lv");
	p.fragmentFunction = bounds_function(t, kBoundsLate, @"bounds_lf");
	if (p.vertexFunction == nil || p.fragmentFunction == nil) {
		return;
	}
	p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
	p.rasterSampleCount = 4;
	if ((pipe = [g_device newRenderPipelineStateWithDescriptor:p error:&error]) == nil) {
		[t fail:@"the pipeline: %@", error.localizedDescription];
		return;
	}
	for (size_t i = 0; i < sizeof(ways) / sizeof(ways[0]); i++) {
		@autoreleasepool {
			const simd_float4 colour = simd_make_float4(0.2f + 0.2f * i, 0.6f, 1.0f - 0.2f * i, 1);
			MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
			    width:40 height:24 mipmapped:NO];
			MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
			id<MTLTexture> to = bounds_texture(MTLPixelFormatRGBA8Unorm, 40, 24, MTLTextureUsageRenderTarget);
			id<MTLCommandBuffer> buffer = [queue commandBuffer];
			id<MTLParallelRenderCommandEncoder> parallel = nil;
			id<MTLRenderCommandEncoder> e;
			NSString *problem = nil;
			uint8_t got[40 * 24 * 4], start[40 * 24 * 4];

			memset(start, 0x33, sizeof(start));
			[to replaceRegion:MTLRegionMake2D(0, 0, 40, 24) mipmapLevel:0 withBytes:start bytesPerRow:160];
			d.textureType = MTLTextureType2DMultisample;
			d.sampleCount = 4;
			d.storageMode = MTLStorageModePrivate;
			d.usage = MTLTextureUsageRenderTarget;
			pass.colorAttachments[0].texture = [g_device newTextureWithDescriptor:d];
			pass.colorAttachments[0].resolveTexture = to;
			pass.colorAttachments[0].loadAction = MTLLoadActionClear;
			pass.colorAttachments[0].storeAction = MTLStoreActionUnknown;
			if (ways[i].parallel) {
				parallel = [buffer parallelRenderCommandEncoderWithDescriptor:pass];
				e = [parallel renderCommandEncoder];
			} else {
				e = [buffer renderCommandEncoderWithDescriptor:pass];
			}
			[e setRenderPipelineState:pipe];
			[e setFragmentBytes:&colour length:sizeof(colour) atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			if (parallel == nil) {
				[e setColorStoreAction:ways[i].action atIndex:0];
			}
			[e endEncoding];
			if (parallel != nil) {
				[parallel setColorStoreAction:ways[i].action atIndex:0];
				[parallel endEncoding];
			}
			if (!finish(buffer, &problem)) {
				bad++;
				[t note:@"%s: %@", ways[i].name, problem];
				continue;
			}
			[to getBytes:got bytesPerRow:160 fromRegion:MTLRegionMake2D(0, 0, 40, 24) mipmapLevel:0];
			for (unsigned k = 0; k < sizeof(got); k++) {
				int want = (int)lrintf(colour[k % 4] * 255);

				if (abs((int)got[k] - want) > 1) {
					bad++;
					[t note:@"%s: byte %u of the resolve texture is %u, %d wanted%s", ways[i].name, k, got[k], want,
					    got[k] == 0x33 ? " (nothing was written)" : ""];
					break;
				}
			}
		}
	}
	if (bad != 0) {
		[t fail:@"%u of 3 store actions given during the pass not carried out", bad];
	} else {
		[t pass:@"3 resolves asked for during the pass, each done"];
	}
}

/*
 * A kernel that writes one texture and samples others up to the last slot, through a sampler that holds the edge. What is
 * counted for the samplers is not what is counted for the textures and images together: that many do not fit the GPU's
 * field on the K40, and the sampler was then a zeroed one, which repeats.
 */
static void
test_bounds_mixed(MetalTest *t)
{
	const uint8_t row[2][4] = { { 10, 60, 160, 250 }, { 30, 90, 120, 200 } };
	id<MTLComputePipelineState> pipe;
	id<MTLTexture> to, from[2];
	id<MTLBuffer> out;
	id<MTLCommandBuffer> buffer;
	id<MTLComputeCommandEncoder> e;
	NSString *problem = nil;
	uint8_t wrote[4] = { 0 };

	if (g_device == nil) {
		[t skip:@"no device"];
		return;
	}
	if ((pipe = bounds_compute(t, kBoundsMixed, @"bounds_mixed")) == nil) {
		return;
	}
	to = bounds_texture(MTLPixelFormatRGBA8Unorm, 1, 1, MTLTextureUsageShaderWrite);
	out = [g_device newBufferWithLength:16 options:MTLResourceStorageModeShared];
	for (unsigned i = 0; i < 2; i++) {
		from[i] = bounds_texture(MTLPixelFormatR8Unorm, 4, 1, MTLTextureUsageShaderRead);
		[from[i] replaceRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0 withBytes:row[i] bytesPerRow:4];
	}
	buffer = [[g_device newCommandQueue] commandBuffer];
	e = [buffer computeCommandEncoder];
	[e setComputePipelineState:pipe];
	[e setTexture:to atIndex:0];
	[e setTexture:from[0] atIndex:1];
	[e setTexture:from[1] atIndex:30];
	[e setSamplerState:[g_device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]] atIndex:0];
	[e setBuffer:out offset:0 atIndex:0];
	[e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
	[e endEncoding];
	if (!finish(buffer, &problem)) {
		[t fail:@"%@", problem];
		return;
	}
	[to getBytes:wrote bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
	for (unsigned i = 0; i < 2; i++) {
		float value = ((const float *)out.contents)[i] * 255;

		if (fabsf(value - row[i][3]) > 1 || abs((int)wrote[i] - row[i][3]) > 1) {
			[t fail:@"the texture at %u reads %.0f past its edge, %u wanted; %u written", i ? 30 : 1, value, row[i][3], wrote[i]];
			return;
		}
	}
	[t pass:@"textures 1 and 30 sampled past their edge beside an image at 0: the edge's texel each"];
}
