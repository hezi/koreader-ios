/* iOS launcher for KOReader.

   Counterpart of base/osx_loader.c. SDL3's iOS support replaces
   `main` with a wrapper that calls UIApplicationMain first; once
   the runloop is up, it invokes our `SDL_main` (this file's main),
   which then boots Lua and hands off to reader.lua.

   Differences vs. macOS:
   - iOS apps have a flat bundle (no Contents/), and the working
     directory at launch is opaque, so we resolve paths via NSBundle.
   - `_NSGetExecutablePath` + `chdir(dirname/../koreader)` would land
     somewhere unrelated to the bundle.
*/

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#include <SDL3/SDL_main.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/syslimits.h>

#include "lua.h"
#include "lualib.h"
#include "lauxlib.h"

/* ios_filepicker.m: the file that started the app, or NULL. */
const char *ko_ios_launch_file(void);

#define LOGNAME "iOS loader"
#define LANGUAGE "en_US.UTF-8"
#define LUA_ERROR "failed to run lua chunk: %s\n"

/* Nothing reads stdout/stderr of a sideloaded app. Send them to crash.log in
 * Documents: the Files app can reach it, and KOReader's own bug report uses
 * that name. The log of the previous run is kept as crash.prev.log.
 * With a console attached (Xcode, simctl --console-pty), leave them alone. */
static NSString *redirect_output(NSString *dir) {
    if (isatty(STDERR_FILENO)) return nil;
    NSString *log = [dir stringByAppendingPathComponent:@"crash.log"];
    NSString *prev = [dir stringByAppendingPathComponent:@"crash.prev.log"];
    rename([log fileSystemRepresentation], [prev fileSystemRepresentation]);
    if (freopen([log fileSystemRepresentation], "w", stdout)) {
        setvbuf(stdout, NULL, _IOLBF, 0);
        dup2(fileno(stdout), STDERR_FILENO);
    }
    return log;
}

/* SDL keeps the process alive after main() returns, so without this an error
 * would leave nothing but a black screen or a picture that doesn't react. */
static void show_error(NSString *error, NSString *logPath) {
    fflush(stdout);
    NSString *tail = @"";
    NSData *data = logPath ? [NSData dataWithContentsOfFile:logPath] : nil;
    if (data.length > 0) {
        NSUInteger from = data.length > 6000 ? data.length - 6000 : 0;
        NSData *end = [data subdataWithRange:NSMakeRange(from, data.length - from)];
        tail = [[NSString alloc] initWithData:end encoding:NSUTF8StringEncoding]
            ?: [[NSString alloc] initWithData:end encoding:NSISOLatin1StringEncoding];
    }

    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            scene = (UIWindowScene *)s;
            break;
        }
    }
    static UIWindow *window;
    window = scene ? [[UIWindow alloc] initWithWindowScene:scene]
                   : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];

    UITextView *text = [[UITextView alloc] initWithFrame:window.bounds];
    text.editable = NO;
    text.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAlways;
    text.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    text.text = [NSString stringWithFormat:
        @"KOReader has stopped because of an error.\nClose the app and open it again.\n\n"
         "%@\n\n--- crash.log ---\n%@", error, tail];

    UIViewController *controller = [UIViewController new];
    controller.view = text;
    window.windowLevel = UIWindowLevelAlert;
    window.rootViewController = controller;
    [window makeKeyAndVisible];
}

static int traceback(lua_State *L) {
    luaL_traceback(L, L, lua_tostring(L, 1), 1);
    return 1;
}

static int run_file(lua_State *L, const char *path) {
    lua_pushcfunction(L, traceback);
    int handler = lua_gettop(L);
    int retval = luaL_loadfile(L, path);
    if (!retval) retval = lua_pcall(L, 0, 0, handler);
    lua_remove(L, handler);
    return retval;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        /* iOS sandbox: use the per-app Documents dir for user data. */
        NSArray<NSString *> *docs = NSSearchPathForDirectoriesInDomains(
            NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *logPath = nil;
        if (docs.count > 0) {
            setenv("KO_HOME", [docs[0] fileSystemRepresentation], 1);
            logPath = redirect_output(docs[0]);
        }

        NSString *resourcePath = [[NSBundle mainBundle] resourcePath];
        if (!resourcePath) {
            fprintf(stderr, "[%s]: NSBundle resourcePath is nil\n", LOGNAME);
            return EXIT_FAILURE;
        }

        // The asset directory is `app/` rather than `koreader/` because the
        // launcher exec is named `KOReader` and APFS is case-insensitive by
        // default — `KOReader.app/KOReader` (file) and `KOReader.app/koreader/`
        // (dir) would collide.
        NSString *koreaderDir = [resourcePath stringByAppendingPathComponent:@"app"];
        if (chdir([koreaderDir fileSystemRepresentation]) != 0) {
            fprintf(stderr, "[%s]: chdir(%s) failed\n", LOGNAME,
                    [koreaderDir fileSystemRepresentation]);
            show_error(@"The app folder is missing from the bundle.", logPath);
            return EXIT_FAILURE;
        }

        if (setenv("LC_ALL", LANGUAGE, 1) != 0) {
            fprintf(stderr, "[%s]: setenv LC_ALL failed\n", LOGNAME);
            return EXIT_FAILURE;
        }

        /* On iOS the SDL window must match the display, otherwise the
         * default 600x800 emulator window leaves touches outside its
         * bounds doing nothing. Triggering the SDL_FULLSCREEN code path
         * makes SDL query SDL_GetCurrentDisplayMode and size to the
         * actual screen. */
        setenv("SDL_FULLSCREEN", "1", 1);

        /* Disable SDL's synthesis of mouse events from touches. On iOS
         * SDL3 fires both a FINGER_DOWN and a synthetic MOUSE_BUTTON_DOWN
         * for every tap, and the synthesized event isn't reliably tagged
         * with SDL_TOUCH_MOUSEID — so KOReader's input filter accepts
         * both and registers each tap twice. We have the real finger
         * events; we don't need fake mouse ones. */
        setenv("SDL_TOUCH_MOUSE_EVENTS", "0", 1);

        /* Tell Lua plugins (e.g. iosfilepicker.koplugin) we're on iOS.
         * KOReader still self-identifies as the SDL emulator otherwise. */
        setenv("KO_IOS", "1", 1);

        lua_State *L = luaL_newstate();
        luaL_openlibs(L);

        int retval = luaL_dostring(L, "arg = {}");
        if (retval) {
            fprintf(stderr, LUA_ERROR, lua_tostring(L, -1));
            goto quit;
        }

        /* Started through "Open in KOReader": open that file. */
        const char *launchFile = ko_ios_launch_file();
        if (launchFile) {
            lua_getglobal(L, "arg");
            lua_pushstring(L, launchFile);
            lua_rawseti(L, -2, 1);
            lua_pop(L, 1);
        }

        char buffer[PATH_MAX];
        for (int i = 1; i < argc; ++i) {
            if (snprintf(buffer, PATH_MAX, "table.insert(arg, '%s')", argv[i]) >= 0) {
                retval = luaL_dostring(L, buffer);
                if (retval) {
                    fprintf(stderr, LUA_ERROR, lua_tostring(L, -1));
                    goto quit;
                }
            }
        }

        retval = run_file(L, "reader.lua");
        if (retval) {
            const char *message = lua_tostring(L, -1);
            fprintf(stderr, LUA_ERROR, message);
            show_error(message ? @(message) : @"unknown error", logPath);
        }

quit:
        lua_close(L);
        unsetenv("LC_ALL");
        unsetenv("KO_HOME");
        unsetenv("SDL_FULLSCREEN");
        unsetenv("SDL_TOUCH_MOUSE_EVENTS");
        unsetenv("KO_IOS");
        return retval;
    }
}
