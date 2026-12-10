# Regenerate only after adding app source files. Requires the xcodeproj gem.
require 'xcodeproj'
root = File.expand_path('..', __dir__)
Dir.chdir(root)
p = Xcodeproj::Project.new('Daymail.xcodeproj')
t = p.new_target(:application, 'Daymail', :osx, '26.0')
g = p.main_group.new_group('Daymail', 'Sources/Daymail')
Dir['Sources/Daymail/*.swift'].sort.each { |path| t.add_file_references([g.new_file(File.basename(path))]) }
pkg = p.new(Xcodeproj::Project::Object::XCLocalSwiftPackageReference)
pkg.relative_path = '.'
p.root_object.package_references << pkg
dep = p.new(Xcodeproj::Project::Object::XCSwiftPackageProductDependency)
dep.product_name = 'DaymailBridge'
t.package_product_dependencies << dep
bf = p.new(Xcodeproj::Project::Object::PBXBuildFile)
bf.product_ref = dep
t.frameworks_build_phase.files << bf
browser = t.new_shell_script_build_phase('Package newsletter browser')
browser.input_paths = %w[package-unsubscribe-browser.sh unsubscribe/worker.mjs unsubscribe/public-proxy.mjs unsubscribe/decision.schema.json].map { |file| "$(SRCROOT)/scripts/#{file}" }
browser.output_paths = ['$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/NewsletterBrowser/ready']
browser.shell_script = '"$SRCROOT/scripts/package-unsubscribe-browser.sh" "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/NewsletterBrowser"'
t.build_configurations.each do |c|
  c.build_settings.merge!({'INFOPLIST_FILE'=>'Daymail-Info.plist','GENERATE_INFOPLIST_FILE'=>'NO',
    'PRODUCT_BUNDLE_IDENTIFIER'=>'local.daymail.client','SWIFT_VERSION'=>'6.0','CODE_SIGN_IDENTITY'=>'-',
    'MARKETING_VERSION'=>'0.7.0','CURRENT_PROJECT_VERSION'=>'13','ENABLE_HARDENED_RUNTIME'=>'YES',
    'CODE_SIGN_ENTITLEMENTS'=>'Daymail.entitlements',
    'LD_RUNPATH_SEARCH_PATHS'=>'$(inherited) @executable_path/../Frameworks'})
  c.build_settings['CODE_SIGN_INJECT_BASE_ENTITLEMENTS'] = 'NO' if c.name == 'Release'
end
ui = p.new_target(:ui_test_bundle, 'DaymailUITests', :osx, '26.0')
ui.add_dependency(t)
tests = p.main_group.new_group('DaymailUITests', 'Tests/DaymailUITests')
Dir['Tests/DaymailUITests/*.swift'].sort.each { |path| ui.add_file_references([tests.new_file(File.basename(path))]) }
ui.build_configurations.each do |config|
  config.build_settings.merge!({
    'GENERATE_INFOPLIST_FILE' => 'YES',
    'TEST_TARGET_NAME' => 'Daymail',
    'PRODUCT_BUNDLE_IDENTIFIER' => 'local.daymail.client.uitests',
    'SWIFT_VERSION' => '6.0',
    'CODE_SIGN_IDENTITY' => '-'
  })
end
render = p.new_target(:unit_test_bundle, 'DaymailRenderingTests', :osx, '26.0')
render_group = p.main_group.new_group('DaymailRenderingTests', 'Tests/DaymailRenderingTests')
Dir['Tests/DaymailRenderingTests/*.swift'].sort.each { |path| render.add_file_references([render_group.new_file(File.basename(path))]) }
render.add_file_references(g.files.reject { |file| file.path == 'DaymailApp.swift' })
render_bridge = p.new(Xcodeproj::Project::Object::XCSwiftPackageProductDependency)
render_bridge.product_name = 'DaymailBridge'
render.package_product_dependencies << render_bridge
link_bridge = p.new(Xcodeproj::Project::Object::PBXBuildFile)
link_bridge.product_ref = render_bridge
render.frameworks_build_phase.files << link_bridge
render.build_configurations.each do |config|
  config.build_settings.merge!({
    'GENERATE_INFOPLIST_FILE' => 'YES',
    'PRODUCT_BUNDLE_IDENTIFIER' => 'local.daymail.client.renderingtests',
    'SWIFT_VERSION' => '6.0',
    'CODE_SIGN_IDENTITY' => '-'
  })
end
# Resolve system frameworks relative to the selected SDK on each Mac.
p.files.each do |file|
  next unless file.path&.match?(%r{/System/Library/Frameworks/})
  file.path = "System/Library/Frameworks/#{File.basename(file.path)}"
  file.source_tree = 'SDKROOT'
end
p.predictabilize_uuids
p.save
scheme = Xcodeproj::XCScheme.new
scheme.add_build_target(t)
scheme.set_launch_target(t)
scheme.add_test_target(ui)
scheme.add_test_target(render)
scheme.save_as(p.path, 'Daymail', true)

# Rendering tests run independently of Accessibility permission on build machines.
render_scheme = Xcodeproj::XCScheme.new
render_scheme.add_build_target(render)
render_scheme.add_test_target(render)
render_scheme.save_as(p.path, 'DaymailRendering', true)
