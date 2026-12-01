Pod::Spec.new do |s|
  s.name             = 'kastora_engine'
  s.version          = '0.1.0'
  s.summary          = 'Kastora app-side bridge: broadcast control, displays and discovery.'
  s.homepage         = 'https://github.com/np54654/Kastora'
  s.license          = { :type => 'Proprietary' }
  s.author           = 'Kastora'
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*.swift'
  s.dependency 'Flutter'
  s.platform         = :ios, '17.0'
  s.swift_version    = '5.9'
end
