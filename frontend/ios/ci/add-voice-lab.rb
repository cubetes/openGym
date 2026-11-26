# Voice lab (throwaway test build, never shipped): links sherpa-onnx and onnxruntime (static
# xcframeworks, kept untracked in ios/App/VoiceLab/vendor, with sherpa's SherpaOnnx.swift wrapper, its
# `#if SWIFT_PACKAGE` around `import SherpaOnnxC` removed) into the App target and compiles App/VoiceLab.swift plus CueAudioCore/VoiceLabMath.swift.
# Run it after add-watch-app.rb; running it again changes nothing.
#
#   ruby frontend/ios/ci/add-voice-lab.rb
require 'xcodeproj'

dir = File.expand_path('../App', __dir__)
vendor = File.join(dir, 'VoiceLab', 'vendor')
%w[SherpaOnnx.swift sherpa-onnx.xcframework onnxruntime.xcframework].each { |f| abort "missing #{vendor}/#{f}" unless File.exist?(File.join(vendor, f)) }

proj = Xcodeproj::Project.open(File.join(dir, 'App.xcodeproj'))
app = proj.targets.find { |t| t.name == 'App' }
abort 'no App target' unless app
if app.source_build_phase.files_references.any? { |r| r.path == 'VoiceLab.swift' }
  puts 'voice lab is already in the project'
  exit 0
end

app_group = proj.main_group.children.find { |g| g.respond_to?(:path) && g.path == 'App' }
abort 'no App group' unless app_group
app.add_file_references(%w[VoiceLab.swift ../VoiceLab/vendor/SherpaOnnx.swift ../CueAudioCore/Sources/CueAudioCore/VoiceLabMath.swift].map { |p| app_group.new_file(p) })

%w[sherpa-onnx onnxruntime].each do |n|
  ref = proj.main_group.new_file("VoiceLab/vendor/#{n}.xcframework")
  app.frameworks_build_phase.add_file_reference(ref)
end

app.build_configurations.each do |c|
  flags = Array(c.build_settings['OTHER_LDFLAGS'] || '$(inherited)')
  c.build_settings['OTHER_LDFLAGS'] = flags + ['-lc++'] unless flags.include?('-lc++')
end

proj.save
puts 'added the voice lab to App'
