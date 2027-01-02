// Only Git may advance the tap checkout. Never reset, stash, switch branches,
// change remotes, or write a formula, cask, or installed app ourselves.
static NSString *tapGit(NSString *path, NSArray *args) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/git"];
    task.currentDirectoryURL = [NSURL fileURLWithPath:path];
    task.environment = @{@"PATH": @"/usr/bin:/bin", @"GIT_CONFIG_NOSYSTEM": @"1",
        @"GIT_CONFIG_GLOBAL": @"/dev/null", @"GIT_TERMINAL_PROMPT": @"0",
        @"GIT_ALLOW_PROTOCOL": @"https", @"GIT_OPTIONAL_LOCKS": @"0"};
    task.arguments = [@[@"-c", @"core.hooksPath=/dev/null", @"-c", @"core.fsmonitor=false",
        @"-c", @"http.followRedirects=false", @"-c", @"credential.helper=",
        @"-c", @"http.lowSpeedLimit=1", @"-c", @"http.lowSpeedTime=10",
        @"-c", @"submodule.recurse=false"] arrayByAddingObjectsFromArray:args];
    task.standardInput = task.standardError = NSFileHandle.fileHandleWithNullDevice;
    NSPipe *output = [NSPipe pipe];
    task.standardOutput = output;
    if (![task launchAndReturnError:nil]) return nil;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC),
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            if (task.running) [task terminate];
        });
    NSData *data = [output.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus != 0) return nil;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
}

static BOOL cleanTap(NSString *path, NSString *url) {
    NSString *git = [path stringByAppendingPathComponent:@".git"];
    BOOL directory = NO;
    return [canonical(git) isEqual:git] &&
        [NSFileManager.defaultManager fileExistsAtPath:git isDirectory:&directory] && directory &&
        [tapGit(path, @[@"rev-parse", @"--show-toplevel"]) isEqual:path] &&
        [tapGit(path, @[@"remote", @"get-url", @"--all", @"origin"]) isEqual:url] &&
        [tapGit(path, @[@"symbolic-ref", @"-q", @"HEAD"]) isEqual:@"refs/heads/main"] &&
        [tapGit(path, @[@"rev-parse", @"--symbolic-full-name", @"@{upstream}"]) isEqual:@"refs/remotes/origin/main"] &&
        tapGit(path, @[@"merge-base", @"--is-ancestor", @"HEAD", @"refs/remotes/origin/main"]) &&
        [tapGit(path, @[@"status", @"--porcelain", @"--untracked-files=normal", @"--ignored"]) isEqual:@""];
}
