#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint brainframe_sync_flutter.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'brainframe_sync_flutter'
  s.version          = '0.0.1'
  s.summary          = 'Peer discovery for brainframe_sync, through Bonjour.'
  s.description      = <<-DESC
Announces a BrainFrame peer and browses for others with the system's Bonjour
service, for the brainframe_sync_flutter plugin.
                       DESC
  s.homepage         = 'https://github.com/BrainFrameTech/brainframe-sync'
  s.license          = { :type => 'MPL-2.0', :file => '../LICENSE' }
  s.author           = { 'BrainFrame' => 'https://github.com/BrainFrameTech' }
  s.source           = { :path => '.' }
  s.source_files = 'brainframe_sync_flutter/Sources/brainframe_sync_flutter/**/*'
  s.dependency 'Flutter'
  s.platform = :ios, '13.0'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'

  # If your plugin requires a privacy manifest, for example if it uses any
  # required reason APIs, update the PrivacyInfo.xcprivacy file to describe your
  # plugin's privacy impact, and then uncomment this line. For more information,
  # see https://developer.apple.com/documentation/bundleresources/privacy_manifest_files
  # s.resource_bundles = {'brainframe_sync_flutter_privacy' => ['brainframe_sync_flutter/Sources/brainframe_sync_flutter/PrivacyInfo.xcprivacy']}
end
