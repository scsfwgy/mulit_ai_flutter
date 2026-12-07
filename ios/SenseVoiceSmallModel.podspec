Pod::Spec.new do |s|
  s.name = 'SenseVoiceSmallModel'
  s.version = '2024.7.17'
  s.summary = 'Alibaba Group SenseVoiceSmall INT8 model for offline speech recognition'
  s.homepage = 'https://huggingface.co/FunAudioLLM/SenseVoiceSmall'
  s.license = { :type => 'FunASR Model License 1.1', :text => 'See AI Link’s in-app open-source licenses.' }
  s.author = 'Alibaba Group'
  s.source = {
    :http => 'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17.tar.bz2',
    :sha256 => '7d1efa2138a65b0b488df37f8b89e3d91a60676e416f515b952358d83dfd347e'
  }
  s.platform = :ios, '15.0'
  s.resource_bundles = { 'AILinkSenseVoice' => ['model.int8.onnx', 'tokens.txt'] }
end
