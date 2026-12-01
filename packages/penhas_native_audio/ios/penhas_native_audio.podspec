Pod::Spec.new do |s|
  s.name = 'penhas_native_audio'
  s.version = '0.1.0'
  s.summary = 'PenhaS native evidence capture and retained background uploads.'
  s.description = s.summary
  s.homepage = 'https://azmina.com.br'
  s.license = { :type => 'Proprietary' }
  s.author = { 'PenhaS' => 'penhas@azmina.com.br' }
  s.source = { :path => '.' }
  s.source_files = 'Classes/**/*'
  s.dependency 'Flutter'
  s.platform = :ios, '14.0'
  s.swift_version = '5.9'
end
