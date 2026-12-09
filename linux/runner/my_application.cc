#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  // The launcher window; a second start (another process) activates this
  // instance again and only brings the window to the front.
  GtkWindow* window;
  // "srb2al/window": window opacity from the launcher theme.
  FlMethodChannel* window_channel;
  // "srb2al/links": forwards srb2al:// URLs from remote instances.
  FlMethodChannel* link_channel;
  gboolean compact_mode;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Sets the window icon from data/srb2al.png next to the
// binary (also inside the AppImage). Used by X11 window managers and taskbars;
// on Wayland the compositor takes the icon from the .desktop file instead.
static void set_window_icon(GtkWindow* window) {
  g_autofree gchar* exe = g_file_read_link("/proc/self/exe", nullptr);
  if (exe == nullptr) {
    return;
  }
  g_autofree gchar* dir = g_path_get_dirname(exe);
  g_autofree gchar* icon =
      g_build_filename(dir, "data", "srb2al.png", nullptr);
  if (g_file_test(icon, G_FILE_TEST_EXISTS)) {
    gtk_window_set_icon_from_file(window, icon, nullptr);
  }
}

static gboolean looks_like_join_link(const char* arg) {
  if (arg == nullptr || g_ascii_strncasecmp(arg, "srb2al://", 9) != 0) {
    return FALSE;
  }
  const char* p = arg + 9;
  gint parts = 0;
  while (*p != '\0' && *p != '?' && *p != '#') {
    while (*p == '/') p++;
    if (*p == '\0' || *p == '?' || *p == '#') break;
    parts++;
    while (*p != '\0' && *p != '/' && *p != '?' && *p != '#') p++;
  }
  return parts >= 2 && parts <= 3;
}

static gboolean has_link_arg(char* const* argv) {
  if (argv == nullptr) return FALSE;
  for (gint i = 0; argv[i] != nullptr; i++) {
    if (looks_like_join_link(argv[i])) {
      return TRUE;
    }
  }
  return FALSE;
}

// "srb2al/window" calls from Dart: setOpacity(double 0..1) — the whole window
// (needs a compositing window manager on X11; Wayland always composites) and
// expandWindow() when transitioning out of compact link-launch mode.
static void window_method_cb(FlMethodChannel* channel, FlMethodCall* call,
                             gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  g_autoptr(FlMethodResponse) response = nullptr;
  const gchar* name = fl_method_call_get_name(call);
  if (g_strcmp0(name, "setOpacity") == 0) {
    FlValue* args = fl_method_call_get_args(call);
    double opacity = 1.0;
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_FLOAT) {
      opacity = fl_value_get_float(args);
    }
    if (opacity < 0.2) opacity = 0.2;
    if (opacity > 1.0) opacity = 1.0;
    if (self->window != nullptr) {
      gtk_widget_set_opacity(GTK_WIDGET(self->window), opacity);
    }
    response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(fl_value_new_bool(TRUE)));
  } else if (g_strcmp0(name, "expandWindow") == 0) {
    if (!self->compact_mode) {
      response = FL_METHOD_RESPONSE(
          fl_method_success_response_new(fl_value_new_bool(FALSE)));
    } else {
      self->compact_mode = FALSE;
      if (self->window != nullptr) {
        gtk_window_set_resizable(self->window, TRUE);
        GdkGeometry geometry = {};
        geometry.min_width = 960;
        geometry.min_height = 600;
        gtk_window_set_geometry_hints(self->window, nullptr, &geometry,
                                      GDK_HINT_MIN_SIZE);
        gtk_window_resize(self->window, 1280, 720);
        gtk_window_set_position(self->window, GTK_WIN_POS_CENTER);
      }
      response = FL_METHOD_RESPONSE(
          fl_method_success_response_new(fl_value_new_bool(TRUE)));
    }
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  fl_method_call_respond(call, response, nullptr);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  if (self->window != nullptr) {
    gtk_window_present(self->window);
    return;
  }
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->window = window;

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "SRB2 Autonomi Launcher");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "SRB2 Autonomi Launcher");
  }

  self->compact_mode = has_link_arg(self->dart_entrypoint_arguments);
  if (self->compact_mode) {
    gtk_window_set_default_size(window, 560, 540);
    gtk_window_set_resizable(window, FALSE);
    gtk_window_set_position(window, GTK_WIN_POS_CENTER);
  } else {
    gtk_window_set_default_size(window, 1280, 720);
    // Minimum size, so the layout (lists, side panels) cannot be squeezed away.
    GdkGeometry geometry = {};
    geometry.min_width = 960;
    geometry.min_height = 600;
    gtk_window_set_geometry_hints(window, nullptr, &geometry, GDK_HINT_MIN_SIZE);
  }
  set_window_icon(window);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->window_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)), "srb2al/window",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->window_channel,
                                            window_method_cb, self, nullptr);
  self->link_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)), "srb2al/links",
      FL_METHOD_CODEC(codec));

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::command_line (handles both local start and remote
// activations so srb2al:// URLs reach the running instance over D-Bus).
static gint my_application_command_line(GApplication* application,
                                      GApplicationCommandLine* cmdline) {
  MyApplication* self = MY_APPLICATION(application);
  gint argc = 0;
  g_auto(GStrv) argv =
      g_application_command_line_get_arguments(cmdline, &argc);

  if (self->window == nullptr) {
    g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
    if (argc > 1) {
      self->dart_entrypoint_arguments = g_strdupv(argv + 1);
    }
    my_application_activate(application);
    return 0;
  }

  if (self->link_channel != nullptr && argv != nullptr) {
    for (gint i = 1; i < argc; i++) {
      if (argv[i] != nullptr &&
          g_ascii_strncasecmp(argv[i], "srb2al://", 9) == 0) {
        g_autoptr(FlValue) val = fl_value_new_string(argv[i]);
        fl_method_channel_invoke_method(self->link_channel, "onLink", val,
                                        nullptr, nullptr, nullptr);
        break;
      }
    }
  }
  gtk_window_present(self->window);
  return 0;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  g_clear_object(&self->window_channel);
  g_clear_object(&self->link_channel);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->command_line = my_application_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new(gboolean single_instance) {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  // Unique + HANDLES_COMMAND_LINE: the first instance owns APPLICATION_ID on
  // the session bus; a second start forwards its args (e.g. srb2al:// links)
  // to command_line on the first instance and exits.
  const int flags = G_APPLICATION_HANDLES_COMMAND_LINE |
                    (single_instance ? 0 : G_APPLICATION_NON_UNIQUE);
  return MY_APPLICATION(g_object_new(
      my_application_get_type(), "application-id", APPLICATION_ID, "flags",
      static_cast<GApplicationFlags>(flags), nullptr));
}
