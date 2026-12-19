platform :ios, '16.0'
use_frameworks!
inhibit_all_warnings!

target 'Lumen' do
  # VLC engine for MKV, AVI, MPEG-TS and other formats Apple's player can't open.
  pod 'MobileVLCKit', '~> 3.6'
end

post_install do |installer|
  installer.pods_project.targets.each do |t|
    t.build_configurations.each do |c|
      c.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '16.0'
      c.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
    end
  end
end
