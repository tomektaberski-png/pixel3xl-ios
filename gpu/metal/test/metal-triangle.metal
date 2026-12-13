// metal-triangle.metal - the shaders of gpu/metal/test/metal-triangle.mm: one compute
// kernel, then one orange triangle. Built into a metallib by build-bluemetal.sh.
#include <metal_stdlib>
using namespace metal;

kernel void add(device const uint *in [[buffer(0)]], device uint *out [[buffer(1)]],
                uint i [[thread_position_in_grid]])
{
	out[i] = in[i] * 3u + 1u;
}

struct V {
	float4 pos [[position]];
};

vertex V tri_vert(uint vid [[vertex_id]])
{
	const float2 p[3] = { float2(-0.8, -0.8), float2(0.8, -0.8), float2(0.0, 0.8) };
	V o;
	o.pos = float4(p[vid], 0.0, 1.0);
	return o;
}

fragment half4 tri_frag(V in [[stage_in]])
{
	return half4(1.0h, 0.5h, 0.0h, 1.0h);
}
