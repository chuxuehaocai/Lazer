/// The web build has no package to install, so it reports a platform the
/// selection rules never match and a universal architecture.
String hostOperatingSystem() => 'web';

String hostArchitecture() => 'universal';
