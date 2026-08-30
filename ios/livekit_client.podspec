Pod::Spec.new do |s|
  s.name                = 'livekit_client'
  s.version             = '2.11.0'
  s.summary             = 'Open source platform for real-time audio and video.'
  s.description         = 'Open source platform for real-time audio and video.'
  s.homepage            = 'https://livekit.io/'
  s.license             = { :file => '../LICENSE' }
  s.author              = { 'LiveKit' => 'contact@livekit.io' }
  s.source              = { :path => '.' }
  s.source_files        = 'Classes/**/*'
  s.public_header_files = 'Classes/**/*.h'
  s.platform            = :ios, '13.0'
  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version       = '5.0'
  s.static_framework    = true

  s.dependency 'Flutter'
  # PINNED BACK from 144.7559.09. That Darwin build regressed iOS teardown paths:
  # flutter-webrtc #2148 (MediaRecorder.stop crashes on .09, works on .01) and
  # #2153 (EXC_BAD_ACCESS on a background thread when a track is disposed).
  # .08 is the last build before .09 that still carries the audio-processing API this
  # package compiles against; .01 and .04 lack it, so pinning there fails to build.
  # Only the binary moves — no Dart or ObjC change.
  s.dependency 'WebRTC-SDK', '144.7559.08'
  s.dependency 'flutter_webrtc'
end
