using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Input;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Mica.Core;
using Mica.Design;
using WinRT;

namespace Mica.App;

/// <summary>A browser window (macOS BrowserWindow). Two layers over the backdrop: the shell (ShellView), which draws all
/// of mica's interface, and above it the WebView2 of the selected tab, placed into the hole the shell leaves in its
/// content card and clipped to the card's corners. While a menu or card is open, the shell draws it over a
/// preview of the page. The content extends into the title bar; the system caption buttons
/// stay (Snap Layouts, accessibility), empty bar areas move the window, and the shell's controls there take clicks.</summary>
public sealed partial class BrowserWindow : Window
{
    public BrowserModel Model { get; }
    public bool IsKey { get; private set; }
    /// <summary>Height of the first row on Windows: the tall caption buttons are 48 px, macOS uses 44 pt for its bar.</summary>
    public const double Bar = 48;
    readonly Grid root = new();
    readonly Grid pages = new() { HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Stretch };
    readonly ShellView shell;
    readonly Win32.WindowSubclass captionSubclass;
    DesktopAcrylicController? acrylic;
    SystemBackdropConfiguration? backdropConfiguration;
    bool closingConfirmed, quitting, covered, keepPage;
    Windows.Foundation.Rect? pageRect;
    /// <summary>Where the page sits in the window, in DIPs, as the shell last reported it.</summary>
    public Windows.Foundation.Rect? PageRect => pageRect;
    double pageRadius = Radius.Card;
    int coverId, coverGeneration;
    bool shellRaised, findOpen;
    WebView2? shownView;
    Windows.Foundation.Rect? arrangedRect;
    (bool Dark, bool Contrast, bool Glass)? nativeLook;
    Microsoft.UI.Composition.CompositionRoundedRectangleGeometry? pageClip;
    Windows.Graphics.RectInt32[] captionRegions = [], passthroughRegions = [];
    Tab? shownTab;

    public BrowserWindow(BrowserModel model)
    {
        Model = model;
        model.Window = this;
        ExtendsContentIntoTitleBar = true;
        AppWindow.TitleBar.PreferredHeightOption = TitleBarHeightOption.Tall;
        AppWindow.TitleBar.ButtonBackgroundColor = Colors.Transparent;
        AppWindow.TitleBar.ButtonInactiveBackgroundColor = Colors.Transparent;
        root.Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Colors.Transparent);
        shell = new ShellView(model, this);
        captionSubclass = CaptionMessage;
        Win32.SetWindowSubclass(Win32.Handle(this), captionSubclass, 1, 0);
        root.Children.Add(shell);
        root.Children.Add(pages);
        pages.IsHitTestVisible = true;
        Content = root;
        Commands.Install(root, model);
        PlaceInitially();
        if (AppWindow.Presenter is OverlappedPresenter presenter) { presenter.PreferredMinimumWidth = 620; presenter.PreferredMinimumHeight = 460; }
        AppWindow.SetIcon(Appearance.AppIcons.Ico(model.Store.Preferences.AppIcon) ?? Path.Combine(AppContext.BaseDirectory, "Assets", "mica.ico"));
        Activated += (_, e) =>
        {
            IsKey = e.WindowActivationState != WindowActivationState.Deactivated;
            if (backdropConfiguration is not null) backdropConfiguration.IsInputActive = true;
            if (!IsKey) shell.Event("closeMenus");
            Model.Touch();
        };
        AppWindow.Closing += OnClosing;
        Closed += OnClosed;
        AppWindow.Changed += (_, e) => { if (e.DidPresenterChange) { model.FullScreen = AppWindow.Presenter.Kind == AppWindowPresenterKind.FullScreen; } };
        shell.LayoutReported += OnLayout;
        shell.Ready += () => FocusContent();
        model.WebViewCreated += tab => { if (tab.WebView is { } view && view.Parent is null) { Prepare(view); pages.Children.Add(view); } Arrange(); };
        model.Changed += Arrange;
        model.Message += text => _ = Dialogs.Show(this, text);
        UpdateTitle();
    }

    /// <summary>Right edge the shell leaves to the caption buttons, in DIPs.</summary>
    public double CaptionInset
    {
        get
        {
            if (Model.FullScreen) return 0;
            var scale = root.XamlRoot?.RasterizationScale ?? 1;
            var inset = AppWindow.TitleBar.RightInset / scale;
            return inset > 0 ? Math.Ceiling(inset) : Chrome.CaptionInset;
        }
    }

    nint CaptionMessage(nint hwnd, uint message, nuint hit, nint coordinates, nuint id, nuint data)
    {
        const uint rightDown = 0x00A4, rightUp = 0x00A5, destroy = 0x0082;
        const nuint caption = 2;
        if (message == destroy) Win32.RemoveWindowSubclass(hwnd, captionSubclass, id);
        if (hit == caption && message is rightDown or rightUp)
        {
            if (message == rightUp)
            {
                var location = new Win32.Point { X = (short)(long)coordinates, Y = (short)((long)coordinates >> 16) };
                if (Win32.ScreenToClient(hwnd, ref location))
                {
                    var scale = root.XamlRoot?.RasterizationScale ?? 1;
                    shell.Event("captionMenu", new JsonObject { ["x"] = location.X / scale, ["y"] = location.Y / scale });
                }
            }
            return 0;
        }
        return Win32.DefSubclassProc(hwnd, message, hit, coordinates);
    }

    void PlaceInitially()
    {
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        var scale = Win32.DpiFor(this) / 96.0;
        var width = (int)Math.Min(1640 * scale, Math.Max(980 * scale, area.Width * 0.9));
        var height = (int)Math.Min(1080 * scale, Math.Max(680 * scale, area.Height * 0.92));
        if (Program.QA && Program.Has("--narrow")) { width = (int)(640 * scale); height = (int)(620 * scale); }
        width = Math.Min(width, area.Width); height = Math.Min(height, area.Height);
        var offset = Store.Shared.Windows.Count * 28;
        AppWindow.MoveAndResize(new Windows.Graphics.RectInt32(area.X + (area.Width - width) / 2 + offset, area.Y + (area.Height - height) / 2 + offset, width, height));
    }

    public void UpdateTitle() => Title = Model.WindowTitle;

    /// <summary>First appearance: the shell plays the start page entrance itself once it has the state.</summary>
    public void Enter() => Model.Entered = true;

    public void Bring() { Activate(); if (AppWindow.Presenter is OverlappedPresenter p && p.State == OverlappedPresenterState.Minimized) p.Restore(); }

    /// <summary>The shell could not start (no WebView2 Runtime): a plain message instead of an empty window.</summary>
    public void ShellFailed(string reason)
    {
        root.Children.Add(new TextBlock
        {
            Text = Model.Text("не удалось запустить WebView2. установите WebView2 Runtime от Microsoft и перезапустите mica: ", "Не удалось запустить WebView2. Установите WebView2 Runtime от Microsoft и перезапустите mica: ") + reason,
            TextWrapping = TextWrapping.Wrap, Margin = new Thickness(40), VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center, MaxWidth = 520,
        });
    }

    /// <summary>Glass for the shell only: desktop acrylic behind the shell's own tint, kept active when the window loses
    /// focus so the material does not flip to a flat fill. Pages are never blurred. Also colours the caption buttons
    /// for the window's own theme.</summary>
    public void ApplyLook(ShellState.Look look)
    {
        var next = (look.Dark, look.Contrast, look.Glass);
        if (nativeLook == next) return;
        var darkChanged = nativeLook?.Dark != look.Dark;
        nativeLook = next;
        root.RequestedTheme = look.Dark ? ElementTheme.Dark : ElementTheme.Light;
        if (look.Glass && acrylic is null)
        {
            backdropConfiguration = new SystemBackdropConfiguration { IsInputActive = true };
            acrylic = new DesktopAcrylicController { Kind = DesktopAcrylicKind.Base, TintOpacity = 0, LuminosityOpacity = 0.05f };
            acrylic.AddSystemBackdropTarget(this.As<Microsoft.UI.Composition.ICompositionSupportsSystemBackdrop>());
            acrylic.SetSystemBackdropConfiguration(backdropConfiguration);
        }
        else if (!look.Glass && acrylic is not null) { acrylic.Dispose(); acrylic = null; backdropConfiguration = null; }
        if (backdropConfiguration is not null) backdropConfiguration.Theme = look.Dark ? SystemBackdropTheme.Dark : SystemBackdropTheme.Light;
        // Without glass the window behind the transparent shell must still be opaque.
        root.Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(look.Glass ? Colors.Transparent : Resolve(Palette.Shell, look));
        var ink = Resolve(Palette.Ink, look);
        var bar = AppWindow.TitleBar;
        bar.ButtonForegroundColor = ink;
        bar.ButtonHoverForegroundColor = ink;
        bar.ButtonPressedForegroundColor = ink;
        bar.ButtonHoverBackgroundColor = Resolve(Palette.Hover, look);
        bar.ButtonPressedBackgroundColor = Resolve(Palette.Pressed, look);
        bar.ButtonInactiveForegroundColor = Resolve(Palette.Text3, look);
        if (darkChanged)
            foreach (var tab in Model.Tabs)
                if (tab.WebView is { } view) view.DefaultBackgroundColor = PageBackground;
    }

    static Windows.UI.Color Resolve(Swatch s, ShellState.Look look) => Palette.ColorOf(look.Dark ? (look.Contrast ? s.ContrastDark : s.Dark) : (look.Contrast ? s.ContrastLight : s.Light));

    public void SetFullScreen(bool on)
    {
        AppWindow.SetPresenter(on ? AppWindowPresenterKind.FullScreen : AppWindowPresenterKind.Overlapped);
        Model.FullScreen = on;
    }

    public void ToggleFullScreen() => SetFullScreen(AppWindow.Presenter.Kind != AppWindowPresenterKind.FullScreen);

    // Page layer

    Windows.UI.Color PageBackground => nativeLook?.Dark == true ? Windows.UI.Color.FromArgb(255, 0x18, 0x16, 0x15) : Colors.White;

    void Prepare(WebView2 view)
    {
        view.HorizontalAlignment = HorizontalAlignment.Left;
        view.VerticalAlignment = VerticalAlignment.Top;
        view.DefaultBackgroundColor = PageBackground;
    }

    /// <summary>Shows the selected tab's page in the card's hole and hides the others. Hidden pages stay alive; WebView2
    /// is told they are hidden, so Chromium throttles them as WebKit does on macOS.</summary>
    void Arrange()
    {
        var tab = Model.Selected;
        var view = tab is { Error: null, Url: not null } && pageRect is not null ? tab.WebView : null;
        var switched = shownView != view;
        if (switched)
        {
            if (shownView?.Parent == pages) shownView.Visibility = Visibility.Collapsed;
            shownView = view;
            shownTab = view is null ? null : tab;
            arrangedRect = null;
            pageClip = null;
        }

        if (view is not null && pageRect is { } rect && arrangedRect != rect)
        {
            if (arrangedRect is not { } old || old.X != rect.X || old.Y != rect.Y)
                view.Margin = new Thickness(rect.X, rect.Y, 0, 0);
            if (arrangedRect?.Width != rect.Width) view.Width = Math.Max(1, rect.Width);
            if (arrangedRect?.Height != rect.Height) view.Height = Math.Max(1, rect.Height);
            arrangedRect = rect;
        }

        if (!switched) return;
        if (view is not null)
        {
            ClipPage();
            view.Visibility = Visibility.Visible;
            FocusContent();
        }
        if (covered) RefreshCover();
    }

    /// <summary>Rounds the page to the card's corners; the card's hairline and shadow are drawn by the shell around it.</summary>
    void ClipPage()
    {
        if (shownView is not { } view || pageRect is not { } rect) return;
        if (pageClip is null)
        {
            var visual = ElementCompositionPreview.GetElementVisual(view);
            pageClip = visual.Compositor.CreateRoundedRectangleGeometry();
            visual.Clip = visual.Compositor.CreateGeometricClip(pageClip);
        }
        pageClip.Size = new Vector2((float)rect.Width, (float)rect.Height);
        pageClip.CornerRadius = new Vector2((float)pageRadius, (float)pageRadius);
    }

    /// <summary>The shell reports where the page goes and which parts of the bar move the window, after every render
    /// and on each frame of an animated layout change.</summary>
    void OnLayout(JsonElement layout)
    {
        Windows.Foundation.Rect? rect = null;
        if (layout.TryGetProperty("page", out var page) && page.ValueKind == JsonValueKind.Array && page.GetArrayLength() == 4)
            rect = new Windows.Foundation.Rect(page[0].GetDouble(), page[1].GetDouble(), Math.Max(0, page[2].GetDouble()), Math.Max(0, page[3].GetDouble()));
        var nextRadius = layout.TryGetProperty("radius", out var radius) && radius.ValueKind == JsonValueKind.Number ? radius.GetDouble() : pageRadius;
        var clipChanged = nextRadius != pageRadius || (rect is { } r && (pageRect?.Width != r.Width || pageRect?.Height != r.Height));
        pageRadius = nextRadius;
        var previousView = shownView;
        pageRect = rect;
        Arrange();
        if (clipChanged && shownView == previousView) ClipPage();
        var cover = layout.TryGetProperty("covered", out var c) && c.ValueKind == JsonValueKind.True;
        var find = layout.TryGetProperty("find", out var f) && f.ValueKind == JsonValueKind.True;
        var focusFind = find && !cover && (!findOpen || covered);
        findOpen = find;
        // The password offer leaves the keyboard in the page so typing in the field can continue.
        var keep = cover && layout.TryGetProperty("keepPage", out var k) && k.ValueKind == JsonValueKind.True;
        if (cover != covered || keep != keepPage)
        {
            var changedCover = cover != covered;
            var wasKept = keepPage;
            covered = cover; keepPage = keep;
            pages.IsHitTestVisible = !covered;
            if (changedCover)
            {
                coverId = layout.GetProperty("coverId").GetInt32();
                RefreshCover();
            }
            if (covered && !keepPage) shell.FocusShell();
            else if (!covered && !focusFind) FocusContent(onlyFromShell: wasKept);
        }
        if (focusFind)
        {
            shell.FocusShell();
            shell.Event("focusFind");
        }
        Regions(layout);
    }

    void RefreshCover()
    {
        var generation = ++coverGeneration;
        if (!covered)
        {
            RaiseShell(false);
            shell.ClearPagePreview();
        }
        else if (shownTab?.Core is { } core) _ = PrepareCoverAsync(core, generation);
        else
        {
            shell.ClearPagePreview();
            PagePreviewReady(generation);
        }
    }

    // Two overlapping WebView2 controls can hide the lower one. Keep the site visible until the shell has
    // decoded its snapshot, then raise the shell and reveal the overlay in that order.
    async Task PrepareCoverAsync(Microsoft.Web.WebView2.Core.CoreWebView2 core, int generation)
    {
        using var timeout = new CancellationTokenSource(300);
        try
        {
            using var stream = new Windows.Storage.Streams.InMemoryRandomAccessStream();
            await core.CapturePreviewAsync(Microsoft.Web.WebView2.Core.CoreWebView2CapturePreviewImageFormat.Png, stream).AsTask(timeout.Token);
            if (generation != coverGeneration) return;
            if (stream.Size is > 0 and <= 32 * 1024 * 1024)
            {
                using var reader = new Windows.Storage.Streams.DataReader(stream.GetInputStreamAt(0));
                var size = (uint)stream.Size;
                await reader.LoadAsync(size).AsTask(timeout.Token);
                if (generation != coverGeneration) return;
                var bytes = new byte[size];
                reader.ReadBytes(bytes);
                shell.SetPagePreview(generation, bytes);
                await Task.Delay(Timeout.Infinite, timeout.Token);
            }
        }
        catch (Exception e) when (e is InvalidOperationException or COMException or OperationCanceledException) { }
        PagePreviewReady(generation);
    }

    internal void PagePreviewReady(int generation)
    {
        if (generation != coverGeneration || !covered || shellRaised) return;
        RaiseShell(true);
        shell.Event("cover.ready", new JsonObject { ["id"] = coverId });
    }

    void RaiseShell(bool on)
    {
        shellRaised = on;
        Canvas.SetZIndex(shell, on ? 1 : 0);
        Canvas.SetZIndex(pages, on ? 0 : 1);
    }

    /// <summary>Empty bar areas drag the window; the shell's controls there take clicks.</summary>
    void Regions(JsonElement layout)
    {
        if (root.XamlRoot is null) return;
        var scale = root.XamlRoot.RasterizationScale;
        Windows.Graphics.RectInt32[] Read(string key)
        {
            if (!layout.TryGetProperty(key, out var list) || list.ValueKind != JsonValueKind.Array) return [];
            return list.EnumerateArray().Where(r => r.GetArrayLength() == 4).Select(r => new Windows.Graphics.RectInt32(
                (int)Math.Floor(r[0].GetDouble() * scale), (int)Math.Floor(r[1].GetDouble() * scale),
                (int)Math.Ceiling(r[2].GetDouble() * scale), (int)Math.Ceiling(r[3].GetDouble() * scale))).ToArray();
        }
        var caption = Read("caption");
        var passthrough = Read("passthrough");
        if (caption.AsSpan().SequenceEqual(captionRegions) && passthrough.AsSpan().SequenceEqual(passthroughRegions)) return;
        var source = InputNonClientPointerSource.GetForWindowId(AppWindow.Id);
        source.SetRegionRects(NonClientRegionKind.Caption, caption);
        source.SetRegionRects(NonClientRegionKind.Passthrough, passthrough);
        captionRegions = caption;
        passthroughRegions = passthrough;
    }

    /// <summary>A page that appears or comes back from under an overlay takes the keyboard, as in Safari, so edit
    /// shortcuts and keyboard scrolling reach it without a click; otherwise the shell has it.</summary>
    void FocusContent(bool onlyFromShell = false)
    {
        // After the password offer the page normally still has the keyboard; it moved to the shell only when the offer
        // itself was clicked.
        if (onlyFromShell && !shell.HasFocus) return;
        if (!covered && shownTab?.WebView is { Visibility: Visibility.Visible } view) view.Focus(FocusState.Programmatic);
        else shell.FocusShell();
    }

    async void OnClosing(AppWindow sender, AppWindowClosingEventArgs e)
    {
        if (closingConfirmed || quitting) return;
        var running = Model.Downloads.Items.Any(d => d.State is DownloadState.Running or DownloadState.Choosing or DownloadState.Paused);
        var last = Model.Store.Windows.Count == 1;
        if (!running && !last) return;
        e.Cancel = true;
        if (running)
        {
            var answer = await Dialogs.Ask(this, Model.Text("закрыть окно и отменить загрузки?", "Закрыть окно и отменить загрузки?"), Model.Text("незавершённые загрузки этого окна будут отменены", "Незавершённые загрузки этого окна будут отменены"), [Model.Text("отмена", "Отмена"), Model.Text("закрыть", "Закрыть")], destructive: true);
            if (answer != 1) return;
            Model.Downloads.CancelAll();
        }
        // Closing the last window ends mica on Windows; the session keeps it, so the next launch restores it.
        if (last) { Model.Store.Quit(); return; }
        closingConfirmed = true;
        Close();
    }

    public void CloseForQuit() { quitting = true; Close(); }

    void OnClosed(object sender, WindowEventArgs e)
    {
        var store = Model.Store;
        coverGeneration++;
        Dialogs.CancelAll(Model);
        shell.Detach();
        acrylic?.Dispose();
        Model.Dispose();
        store.Windows.Remove(this);
        if (!store.ShuttingDown) store.ScheduleSession();
    }
}

/// <summary>Win32 calls the Windows App SDK does not wrap.</summary>
public static partial class Win32
{
    [StructLayout(LayoutKind.Sequential)]
    internal struct Point { public int X, Y; }
    internal delegate nint WindowSubclass(nint hwnd, uint message, nuint wParam, nint lParam, nuint id, nuint data);

    [DllImport("comctl32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool SetWindowSubclass(nint hwnd, WindowSubclass callback, nuint id, nuint data);
    [DllImport("comctl32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool RemoveWindowSubclass(nint hwnd, WindowSubclass callback, nuint id);
    [LibraryImport("comctl32.dll")]
    internal static partial nint DefSubclassProc(nint hwnd, uint message, nuint wParam, nint lParam);
    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static partial bool ScreenToClient(nint hwnd, ref Point point);
    [System.Runtime.InteropServices.LibraryImport("user32.dll")] private static partial uint GetDpiForWindow(nint hwnd);
    public static uint DpiFor(Window window) { var dpi = GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(window)); return dpi == 0 ? 96 : dpi; }
    public static nint Handle(Window window) => WinRT.Interop.WindowNative.GetWindowHandle(window);
}
