cmake_minimum_required(VERSION 3.15)
project(qjs_tests LANGUAGES C CXX)

include("${QJS_SOURCE}/quickjs.cmake")
add_library(flutter_qjs_plugin SHARED "${QJS_SOURCE}/ffi.cpp")
target_compile_features(flutter_qjs_plugin PRIVATE cxx_std_17)
target_compile_options(flutter_qjs_plugin PRIVATE /utf-8)
target_link_libraries(flutter_qjs_plugin PRIVATE quickjs)
