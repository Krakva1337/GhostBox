#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#ifdef GHOSTBOX_HAS_X11
#include <X11/Xatom.h>
#endif
#endif

#include "flutter/generated_plugin_registrant.h"

// Flutter added this public control after older supported Linux SDKs. Resolve
// it weakly so those SDKs still build and use their default renderer behavior.
extern "C" void fl_dart_project_set_enable_impeller(FlDartProject* project,
                                                     gboolean enabled)
    __attribute__((weak));

static FlMethodChannel* app_icon_channel = nullptr;

static void update_desktop_icon(const gchar* icon_name) {
  gchar* desktop_file = g_build_filename(g_get_user_data_dir(), "applications",
                                         "ghostbox.desktop", nullptr);
  gchar* contents = nullptr;
  gsize length = 0;
  if (g_file_get_contents(desktop_file, &contents, &length, nullptr)) {
    gchar** lines = g_strsplit(contents, "\n", -1);
    for (guint i = 0; lines[i] != nullptr; i++) {
      if (g_str_has_prefix(lines[i], "Icon=")) {
        g_free(lines[i]);
        lines[i] = g_strdup_printf("Icon=%s", icon_name);
        break;
      }
    }
    gchar* updated = g_strjoinv("\n", lines);
    g_file_set_contents(desktop_file, updated, -1, nullptr);
    g_free(updated);
    g_strfreev(lines);
    g_free(contents);
  }
  g_free(desktop_file);
}

static void set_app_icon(FlMethodChannel* channel, FlMethodCall* call,
                         gpointer user_data) {
  (void)channel;
  gboolean changed = FALSE;
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  FlValue* variant_value = fl_value_lookup_string(args, "variant");
  const gchar* variant = variant_value != nullptr &&
                                 fl_value_get_type(variant_value) == FL_VALUE_TYPE_STRING
                             ? fl_value_get_string(variant_value)
                             : nullptr;
  if (g_strcmp0(method, "setAppIcon") == 0 &&
      g_strcmp0(variant, "custom") == 0) {
    FlValue* png_value = fl_value_lookup_string(args, "customPng");
    if (png_value != nullptr &&
        fl_value_get_type(png_value) == FL_VALUE_TYPE_UINT8_LIST) {
      const guint8* png = fl_value_get_uint8_list(png_value);
      const gsize length = fl_value_get_length(png_value);
      GdkPixbufLoader* loader = gdk_pixbuf_loader_new();
      g_autoptr(GError) decode_error = nullptr;
      const gboolean wrote = gdk_pixbuf_loader_write(loader, png, length,
                                                     &decode_error);
      const gboolean closed = wrote &&
          gdk_pixbuf_loader_close(loader, &decode_error);
      GdkPixbuf* pixbuf = gdk_pixbuf_loader_get_pixbuf(loader);
      if (closed && pixbuf != nullptr) {
        gtk_window_set_icon(GTK_WINDOW(user_data), pixbuf);
        changed = TRUE;
        gchar* icon_dir = g_build_filename(g_get_user_data_dir(), "icons",
                                           "hicolor", "512x512", "apps",
                                           nullptr);
        g_mkdir_with_parents(icon_dir, 0755);
        gchar* icon_path = g_build_filename(icon_dir, "ghostbox-custom.png", nullptr);
        const gboolean stored = g_file_set_contents(
            icon_path, reinterpret_cast<const gchar*>(png), length, nullptr);
        if (stored) update_desktop_icon(icon_path);
        g_free(icon_path);
        g_free(icon_dir);
      }
      g_object_unref(loader);
    }
  } else if (g_strcmp0(method, "setAppIcon") == 0 && variant != nullptr) {
    gboolean safe_variant = *variant != '\0';
    for (const gchar* cursor = variant; *cursor != '\0'; cursor++) {
      safe_variant = safe_variant && g_ascii_islower(*cursor);
    }
    if (!safe_variant) {
      g_autoptr(FlValue) result = fl_value_new_bool(FALSE);
      fl_method_call_respond_success(call, result, nullptr);
      return;
    }
    gchar* executable = g_file_read_link("/proc/self/exe", nullptr);
    if (executable != nullptr) {
      gchar* directory = g_path_get_dirname(executable);
      gchar* filename = g_strdup_printf("%s.png", variant);
      gchar* icon_path = g_build_filename(directory, "data", "flutter_assets",
                                          "assets", "icons", filename, nullptr);
      g_autoptr(GError) icon_error = nullptr;
      changed = gtk_window_set_icon_from_file(GTK_WINDOW(user_data), icon_path,
                                               &icon_error);
      gchar* svg_name = g_strdup_printf("%s.svg", variant);
      gchar* svg_path = g_build_filename(directory, "data", "flutter_assets",
                                         "assets", "icons", svg_name, nullptr);
      gchar* svg_contents = nullptr;
      gsize svg_length = 0;
      if (g_file_get_contents(svg_path, &svg_contents, &svg_length, nullptr)) {
        gchar* installed_icon = g_build_filename(g_get_user_data_dir(), "icons",
            "hicolor", "scalable", "apps", "ghostbox.svg", nullptr);
        gchar* installed_dir = g_path_get_dirname(installed_icon);
        g_mkdir_with_parents(installed_dir, 0755);
        if (g_file_set_contents(installed_icon, svg_contents, svg_length, nullptr))
          update_desktop_icon(installed_icon);
        g_free(installed_icon);
        g_free(installed_dir);
        g_free(svg_contents);
      }
      g_free(svg_path);
      g_free(svg_name);
      g_free(icon_path);
      g_free(filename);
      g_free(directory);
      g_free(executable);
    }
  }
  g_autoptr(FlValue) result = fl_value_new_bool(changed);
  fl_method_call_respond_success(call, result, nullptr);
}

struct WindowVisibility {
  GtkWidget* window;
  FlMethodChannel* channel;
  bool visible = true;
#if defined(GDK_WINDOWING_X11) && defined(GHOSTBOX_HAS_X11)
  GdkWindow* root = nullptr;
  Atom current_desktop = None;
  Atom window_desktop = None;
  bool obscured = false;
#endif
};

#if defined(GDK_WINDOWING_X11) && defined(GHOSTBOX_HAS_X11)
static bool read_desktop(Display* display, Window window, Atom property,
                         unsigned long* desktop) {
  Atom type = None;
  int format = 0;
  unsigned long count = 0, remaining = 0;
  unsigned char* data = nullptr;
  const bool valid =
      XGetWindowProperty(display, window, property, 0, 1, False, XA_CARDINAL,
                         &type, &format, &count, &remaining, &data) == Success &&
      type == XA_CARDINAL && format == 32 && count == 1 && data != nullptr;
  if (valid) *desktop = *reinterpret_cast<unsigned long*>(data);
  if (data != nullptr) XFree(data);
  return valid;
}
#endif

static bool window_is_visible(WindowVisibility* state) {
  // Flutter has to present a first frame before the runner maps the window.
  GdkWindow* window = gtk_widget_get_window(state->window);
  if (window == nullptr) return true;
  if (gdk_window_get_state(window) &
      (GDK_WINDOW_STATE_WITHDRAWN | GDK_WINDOW_STATE_ICONIFIED)) {
    return false;
  }
#if defined(GDK_WINDOWING_X11) && defined(GHOSTBOX_HAS_X11)
  if (state->root != nullptr) {
    if (state->obscured) return false;
    Display* display = GDK_WINDOW_XDISPLAY(window);
    unsigned long current = 0, assigned = 0;
    if (read_desktop(display, GDK_WINDOW_XID(state->root),
                     state->current_desktop, &current) &&
        read_desktop(display, GDK_WINDOW_XID(window),
                     state->window_desktop, &assigned) &&
        assigned != 0xffffffffUL && assigned != current) {
      return false;
    }
  }
#endif
  return true;
}

static void publish_visibility(WindowVisibility* state) {
  const bool visible = window_is_visible(state);
  if (visible == state->visible) return;
  state->visible = visible;
  g_autoptr(FlValue) value = fl_value_new_bool(visible);
  fl_method_channel_invoke_method(state->channel, "visibilityChanged", value,
                                  nullptr, nullptr, nullptr);
}

static gboolean on_window_state(GtkWidget*, GdkEventWindowState*, gpointer data) {
  publish_visibility(static_cast<WindowVisibility*>(data));
  return FALSE;
}

static void on_window_map(GtkWidget*, gpointer data) {
  publish_visibility(static_cast<WindowVisibility*>(data));
}

#if defined(GDK_WINDOWING_X11) && defined(GHOSTBOX_HAS_X11)
static GdkFilterReturn on_desktop_property(GdkXEvent* native, GdkEvent*,
                                           gpointer data) {
  auto* state = static_cast<WindowVisibility*>(data);
  const auto* event = static_cast<const XEvent*>(native);
  if (event->type == PropertyNotify &&
      (event->xproperty.atom == state->current_desktop ||
       event->xproperty.atom == state->window_desktop)) {
    publish_visibility(state);
  }
  return GDK_FILTER_CONTINUE;
}

static gboolean on_window_visibility(GtkWidget*, GdkEventVisibility* event,
                                      gpointer data) {
  auto* state = static_cast<WindowVisibility*>(data);
  if (state->root == nullptr) return FALSE;
  state->obscured = event->state == GDK_VISIBILITY_FULLY_OBSCURED;
  publish_visibility(state);
  return FALSE;
}
#endif

static void on_visibility_query(FlMethodChannel*, FlMethodCall* call,
                                gpointer data) {
  if (g_strcmp0(fl_method_call_get_name(call), "isVisible") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  auto* state = static_cast<WindowVisibility*>(data);
  g_autoptr(FlValue) value = fl_value_new_bool(window_is_visible(state));
  fl_method_call_respond_success(call, value, nullptr);
}

static void destroy_visibility(GtkWidget* window, gpointer data) {
  g_signal_handlers_disconnect_by_data(window, data);
  auto* state = static_cast<WindowVisibility*>(data);
#if defined(GDK_WINDOWING_X11) && defined(GHOSTBOX_HAS_X11)
  if (state->root != nullptr) {
    gdk_window_remove_filter(nullptr, on_desktop_property, state);
    g_object_unref(state->root);
  }
#endif
  fl_method_channel_set_method_call_handler(state->channel, nullptr, nullptr,
                                            nullptr);
  g_object_unref(state->channel);
  delete state;
}

static void watch_window_visibility(GtkWidget* window, FlView* view) {
  auto* state = new WindowVisibility{};
  state->window = window;
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  state->channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "app.ghostbox.ghostbox/window_visibility", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(state->channel,
                                            on_visibility_query, state, nullptr);
#if defined(GDK_WINDOWING_X11) && defined(GHOSTBOX_HAS_X11)
  GdkScreen* screen = gtk_widget_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    state->root = GDK_WINDOW(g_object_ref(gdk_screen_get_root_window(screen)));
    Display* display = GDK_WINDOW_XDISPLAY(state->root);
    state->current_desktop = XInternAtom(display, "_NET_CURRENT_DESKTOP", False);
    state->window_desktop = XInternAtom(display, "_NET_WM_DESKTOP", False);
    gdk_window_set_events(state->root, static_cast<GdkEventMask>(
        gdk_window_get_events(state->root) | GDK_PROPERTY_CHANGE_MASK));
    gdk_window_add_filter(nullptr, on_desktop_property, state);
    gtk_widget_add_events(window, GDK_VISIBILITY_NOTIFY_MASK |
                                  GDK_PROPERTY_CHANGE_MASK);
    g_signal_connect(window, "visibility-notify-event",
                     G_CALLBACK(on_window_visibility), state);
  }
#endif
  g_signal_connect(window, "window-state-event", G_CALLBACK(on_window_state),
                   state);
  g_signal_connect(window, "map", G_CALLBACK(on_window_map), state);
  g_signal_connect(window, "destroy", G_CALLBACK(destroy_visibility), state);
}

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GList* windows = gtk_application_get_windows(GTK_APPLICATION(application));
  if (windows != nullptr) {
    gtk_window_present(GTK_WINDOW(windows->data));
    return;
  }
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  const gchar* icon_path = g_getenv("GHOSTBOX_ICON_PATH");
  if (icon_path != nullptr && g_file_test(icon_path, G_FILE_TEST_IS_REGULAR)) {
    g_autoptr(GError) icon_error = nullptr;
    if (!gtk_window_set_icon_from_file(window, icon_path, &icon_error)) {
      g_warning("Could not load GhostBox window icon: %s",
                icon_error->message);
    }
  }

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
    gtk_header_bar_set_title(header_bar, "GhostBox");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "GhostBox");
  }

  // Start with enough room for Flutter's desktop navigation layout while
  // keeping the window usable on smaller displays. Users can resize it down
  // to the compact layout or expand it to make settings easier to navigate.
  gtk_window_set_default_size(window, 1100, 800);
  gtk_window_set_resizable(window, TRUE);
  gtk_widget_set_size_request(GTK_WIDGET(window), 360, 480);

#ifdef GDK_WINDOWING_X11
  // The GTK OpenGL compositor can sample an old 1100x800 frame across a larger
  // X11 window while it waits for the resized Flutter frame. This produces a
  // repeated-tile artifact on some X11 setups. Prefer Flutter's software
  // compositor there; keep an explicit user choice (including "opengl") and
  // leave Wayland on its default shared-texture renderer.
  if (g_getenv("FLUTTER_LINUX_RENDERER") == nullptr) {
    GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(window));
    if (display != nullptr && GDK_IS_X11_DISPLAY(display)) {
      g_setenv("FLUTTER_LINUX_RENDERER", "software", FALSE);
    }
  }
#endif

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);
  if (g_strcmp0(g_getenv("FLUTTER_LINUX_RENDERER"), "software") == 0 &&
      fl_dart_project_set_enable_impeller != nullptr) {
    fl_dart_project_set_enable_impeller(project, FALSE);
  }

  FlView* view = fl_view_new(project);
  g_autoptr(FlStandardMethodCodec) icon_codec = fl_standard_method_codec_new();
  g_set_object(&app_icon_channel,
               fl_method_channel_new(
                   fl_engine_get_binary_messenger(fl_view_get_engine(view)),
                   "app.ghostbox.ghostbox/app_icon",
                   FL_METHOD_CODEC(icon_codec)));
  fl_method_channel_set_method_call_handler(
      app_icon_channel, set_app_icon, g_object_ref(window), g_object_unref);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  watch_window_visibility(GTK_WIDGET(window), view);
  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  // Map the GtkWindow before the first Flutter frame. Tiling WMs can give the
  // mapped window different bounds from its requested size, so deferring the
  // map until after the first frame starts the compositor with stale bounds.
  gtk_widget_show(GTK_WIDGET(window));
  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  // Let GApplication forward the original URI arguments to an already
  // running instance. The app_links GTK plugin handles the command-line/open
  // signals in Dart.
  return FALSE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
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
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     static_cast<GApplicationFlags>(
                                         G_APPLICATION_HANDLES_COMMAND_LINE |
                                         G_APPLICATION_HANDLES_OPEN),
                                     nullptr));
}
