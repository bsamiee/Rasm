#include <metal_stdlib>

struct Colored {
    float3 rgb;
    float weight;
};

struct Frame {
    float2 size;
    float time;
};

constant float3 tint = float3(0.25, 0.5, 1.0);
constant float table[] = {1.0, 2.0, 4.0};

float last_of(const device float* values) { return values[2]; }

float last_of(constant float* values) { return values[2]; }

kernel void colored(device Colored* colors [[buffer(0)]], const device float* weights [[buffer(1)]], constant Frame& frame [[buffer(2)]], uint at [[thread_position_in_grid]]) {
    Colored held = colors[at];
    held.rgb = tint * (float(at) + frame.time);
    held.weight = held.rgb.r + held.rgb.gb.y + last_of(weights) + last_of(table);
    colors[at] = held;
}

template <int Times>
kernel void scaled(device float* values [[buffer(0)]], uint at [[thread_position_in_grid]]) {
    values[at] *= float(Times);
}

#define SCALED(first, second) \
    template [[host_name("scaled_by_" #first)]] kernel void scaled<first>(device float* values, uint at); \
    template [[host_name("scaled_by_" #second)]] kernel void scaled<second>(device float* values, uint at)

SCALED(3, 5);
