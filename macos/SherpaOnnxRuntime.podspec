Pod::Spec.new do |s|
  s.name = 'SherpaOnnxRuntime'
  s.version = '2.0.3'
  s.summary = 'Upstream SherpaOnnxC library for offline speech recognition on macOS'
  s.homepage = 'https://github.com/k2-fsa/sherpa-onnx'
  s.license = { :type => 'Apache-2.0', :file => 'LICENSE' }
  s.author = 'k2-fsa contributors'
  s.source = {
    :http => 'https://pub.dev/api/archives/sherpa_onnx_macos-2.0.3.tar.gz',
    :sha256 => '6028041e790cffebbf1ecec72d49359cb8b63d234cd9c04d75923c67615e6211'
  }
  s.platform = :osx, '12.0'
  s.vendored_libraries = 'macos/sherpa_onnx_macos/sherpa-onnx.xcframework/macos-arm64_x86_64/libsherpa-onnx-c-api.dylib'
  s.preserve_paths = 'macos/sherpa_onnx_macos/sherpa-onnx.xcframework/macos-arm64_x86_64/Headers/**/*'
  headers = '"$(PODS_ROOT)/SherpaOnnxRuntime/macos/sherpa_onnx_macos/sherpa-onnx.xcframework/macos-arm64_x86_64/Headers"'
  s.pod_target_xcconfig = {
    'SWIFT_INCLUDE_PATHS' => "$(inherited) #{headers}",
    'HEADER_SEARCH_PATHS' => "$(inherited) #{headers}",
  }
  s.user_target_xcconfig = {
    'SWIFT_INCLUDE_PATHS' => "$(inherited) #{headers}",
    'HEADER_SEARCH_PATHS' => "$(inherited) #{headers}",
  }
end
