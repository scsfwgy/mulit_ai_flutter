Pod::Spec.new do |s|
  s.name = 'SherpaOnnxRuntime'
  s.version = '2.0.3'
  s.summary = 'Upstream SherpaOnnxC framework for offline speech recognition'
  s.homepage = 'https://github.com/k2-fsa/sherpa-onnx'
  s.license = { :type => 'Apache-2.0', :file => 'LICENSE' }
  s.author = 'k2-fsa contributors'
  s.source = {
    :http => 'https://pub.dev/api/archives/sherpa_onnx_ios-2.0.3.tar.gz',
    :sha256 => '436eada1a4ecff5ab8b45f75379177106c4175eb422c96722ac9983a4504b823'
  }
  s.platform = :ios, '15.0'
  s.vendored_frameworks = 'ios/sherpa_onnx_ios/SherpaOnnxC.xcframework'
end
