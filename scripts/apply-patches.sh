#!/usr/bin/env bash
set -euo pipefail
# Compatibility transformations for validated Snort 3.13.2.0 only.
if grep -Fq 'REQUIRE(entries[&otn->sigInfo].elapsed.count() == root_elapsed.count());' src/detection/detection_options.cc; then
    sed -i 's/elapsed.count() == root_elapsed.count()/elapsed == root_elapsed/' src/detection/detection_options.cc;
fi
sed -i '/typedef uint64_t duration;/a\    using rep = uint64_t;' src/time/tsc_clock.h
sed -i 's/ClockTraits<hr_clock>/ClockTraits<SnortClock>/g' src/latency/packet_latency.cc src/latency/rule_latency.cc
sed -i -e 's/ticks\.count()/TO_TICKS(ticks)/g' -e 's/(1_ticks)\.count()/TO_TICKS(1_ticks)/g' -e 's/stats\.elapsed\.count()/TO_TICKS(stats.elapsed)/g' -e 's/stats\.elapsed_match\.count()/TO_TICKS(stats.elapsed_match)/g' src/profiler/rule_profiler.cc
sed -i '/#define TO_TICKS(t) (t)$/a\#define DURA_MAX UINT64_MAX' src/time/clock_defs.h
sed -i '/#define TO_TICKS(t) (t.count())$/a\#define DURA_MAX hr_duration::max()' src/time/clock_defs.h
sed -i 's/hr_duration::max()/DURA_MAX/g' src/profiler/time_profiler.cc
printf '\nif (USE_TSC_CLOCK)\n    target_sources(flow_test PRIVATE ../../time/tsc_clock.cc)\n    target_sources(survivor_flow_data_test PRIVATE ../../time/tsc_clock.cc)\nendif()\n' >> src/flow/test/CMakeLists.txt
sed -i -e '/^void Field::print(/i\#ifdef REG_TEST' -e '/^void Field::print(/a\#endif' -e '/^bool HttpTestInput::finish(/i\#ifdef REG_TEST' -e '/^void HttpTestInput::scan(/a\#endif' src/service_inspectors/http2_inspect/test/http2_flow_desync_test.cc
printf '\nif (USE_TSC_CLOCK)\n    target_sources(service_state_test PRIVATE ../../../time/tsc_clock.cc)\nendif()\n' >> src/network_inspectors/appid/test/CMakeLists.txt
sed -i -E 's/add_inspection_duration\(([23])\)/add_inspection_duration(clock_ticks(\1))/g' src/flow/test/flow_test.cc
