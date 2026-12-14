;;;; SPDX-FileCopyrightText: Atlas Engineer LLC
;;;; SPDX-License-Identifier: BSD-3-Clause

(nyxt:define-package :nyxt/mode/minimap
  (:documentation "Package for the page minimap panel."))
(in-package :nyxt/mode/minimap)

(define-class minimap-panel (panel-buffer)
  ((mapped-page
    nil
    :type (maybe buffer)
    :export nil
    :documentation "Page this panel is drawing.")
   (updating-p
    nil
    :type boolean
    :export nil
    :documentation "Whether a scroll update is in flight.")
   (pending-p
    nil
    :type boolean
    :export nil
    :documentation "Whether another scroll update should follow the one in flight.")
   (scroll-requested-p
    nil
    :type boolean
    :export nil
    :documentation "Whether the next update should scroll the page to the panel's target.")
   (painting-p
    nil
    :type boolean
    :export nil
    :documentation "Whether a document paint is in flight.")
   (repaint-requested-p
    nil
    :type boolean
    :export nil
    :documentation "Whether another document paint should follow the one in flight.")
   (last-paint-time
    0
    :export nil
    :documentation "Internal real time of the last document paint, or 0 before the first.")
   (closed-p
    nil
    :type boolean
    :export nil
    :documentation "Whether this panel has been removed.")
   (load-handler
    nil
    :type (maybe hooks:handler)
    :export nil
    :documentation "Handler on the mapped page's `buffer-loaded-hook'.")
   (switch-handler
    nil
    :type (maybe hooks:handler)
    :export nil
    :documentation "Handler on the window's `window-set-buffer-hook'."))
  (:export-class-name-p t)
  (:export-accessor-names-p t)
  (:export-predicate-name-p t)
  (:metaclass user-class)
  (:documentation "Panel that shows the whole page, with the visible region marked.
The picture is the page's `document-snapshot'. Scrolling moves the mark. It
does not take a new snapshot while scrolling. Once the page is still, a new
picture is painted when an image has loaded or the document has changed size.
The document is painted offscreen, so the live view is not resized."))

(-> minimap-mappable-p (t) boolean)
(defun minimap-mappable-p (buffer)
  "Whether BUFFER is a page the minimap can follow."
  (and (web-buffer-p buffer)
       (not (panel-buffer-p buffer))
       (not (dead-buffer-p buffer))))

(-> minimap-viewport (list) list)
(defun minimap-viewport (metrics)
  "Return the viewport as fractions of the page, then the page sizes.
METRICS is scroll Y, scroll height, view height, scroll X, scroll width, and
view width. The fractions are top, height, left, and width."
  (destructuring-bind (y scroll-height view-height x scroll-width view-width) metrics
    (let ((scroll-height (max scroll-height 1))
          (scroll-width (max scroll-width 1)))
      (list (max 0 (min 1 (/ y scroll-height)))
            (max 0 (min 1 (/ view-height scroll-height)))
            (max 0 (min 1 (/ x scroll-width)))
            (max 0 (min 1 (/ view-width scroll-width)))
            scroll-height
            view-height
            scroll-width
            view-width))))

(-> minimap-url (minimap-panel string string function) string)
(defun minimap-url (panel id title callback)
  "Return the `lisp' URL that runs CALLBACK for PANEL."
  (quri:render-uri
   (nyxt:lisp-url :id id
             :buffer panel
             :title title
             :callback callback)))

(-> minimap-kick (minimap-panel &key (:scroll boolean)) t)
(defun minimap-kick (panel &key scroll)
  "Ask PANEL to read the page scroll position.
When SCROLL is set, move the page to the position the panel stored first.
Updates that arrive while one is in flight collapse into a single follow-up."
  (let (begin)
    (sera:synchronized (panel)
      (when scroll
        (setf (scroll-requested-p panel) t))
      (setf (pending-p panel) t)
      (unless (updating-p panel)
        (setf (updating-p panel) t
              begin t)))
    (when begin
      (run-thread "minimap"
        (minimap-refresh-loop panel))))
  nil)

(-> minimap-refresh-loop (minimap-panel) t)
(defun minimap-refresh-loop (panel)
  "Apply collapsed scroll updates until none remain."
  (loop
    (let (scroll-p)
      (sera:synchronized (panel)
        (unless (and (pending-p panel)
                     (not (closed-p panel))
                     (not (dead-buffer-p panel)))
          (setf (updating-p panel) nil)
          (return))
        (setf (pending-p panel) nil
              scroll-p (scroll-requested-p panel)
              (scroll-requested-p panel) nil))
      (handler-case (minimap-pull panel scroll-p)
        (error (condition)
          (log:debug "Minimap refresh failed: ~a" condition)))))
  nil)

(-> minimap-read-target (minimap-panel) (or null cons))
(defun minimap-read-target (panel)
  "Return the scroll position PANEL is asking for, and clear it."
  (let ((value (ffi-buffer-evaluate-javascript
                panel
                "(function(){var api=window.nyxtMinimap;if(!api||!api.target)return null;var t=api.target;api.target=null;return t;})()")))
    (when (and (consp value)
               (numberp (first value))
               (numberp (second value)))
      value)))

(-> minimap-read-metrics (buffer real real boolean) (or null list))
(defun minimap-read-metrics (page x y scroll-p)
  "Return PAGE's scroll metrics. Scroll to X and Y first when SCROLL-P is set."
  (let ((value (ffi-buffer-evaluate-javascript
                page
                (format nil "(function(){if(~a)window.scrollTo(~,2f,~,2f);var e=document.scrollingElement||document.documentElement;return [window.scrollY||0,(e&&e.scrollHeight)||1,window.innerHeight||1,window.scrollX||0,(e&&e.scrollWidth)||1,window.innerWidth||1];})()"
                        (if scroll-p "true" "false")
                        x
                        y))))
    (when (and (consp value)
               (= (length value) 6)
               (every #'numberp value))
      value)))

(-> minimap-show-viewport (minimap-panel list) t)
(defun minimap-show-viewport (panel metrics)
  "Move PANEL's mark to METRICS."
  (destructuring-bind (top height left width scroll-height view-height scroll-width view-width)
      (minimap-viewport metrics)
    (ffi-buffer-evaluate-javascript-async
     panel
     (format nil "if(window.nyxtMinimap)window.nyxtMinimap.showViewport(~,5f,~,5f,~,5f,~,5f,~,2f,~,2f,~,2f,~,2f);"
             top height left width
             scroll-height view-height scroll-width view-width)))
  nil)

(-> minimap-send-image (minimap-panel vector) t)
(defun minimap-send-image (panel bytes)
  "Show BYTES, a JPEG, as PANEL's picture of the page."
  (handler-case
      (let ((url (uiop:strcat "data:image/jpeg;base64,"
                              (cl-base64:usb8-array-to-base64-string bytes))))
        (ffi-buffer-evaluate-javascript-async
         panel
         (format nil "if(window.nyxtMinimap)window.nyxtMinimap.showImage(~a);"
                 (cl-json:encode-json-to-string url))))
    (error (condition)
      (log:debug "Minimap image failed: ~a" condition)))
  nil)

(-> minimap-show-image (minimap-panel) t)
(defun minimap-show-image (panel)
  "Show the mapped page's document snapshot, or ask for one when it has none.
The paint is offscreen. It does not resize the live view."
  (let ((page (mapped-page panel)))
    (when (minimap-mappable-p page)
      (let ((bytes (document-snapshot page)))
        (if (and (vectorp bytes) (plusp (length bytes)))
            (minimap-send-image panel bytes)
            (minimap-request-repaint panel)))))
  nil)

(-> minimap-repaint-delay (minimap-panel) real)
(defun minimap-repaint-delay (panel)
  "Seconds PANEL should wait before painting.
The first paint waits a quarter-second for the page to settle. A later paint
waits until a second has passed since the previous one."
  (let ((last (last-paint-time panel)))
    (if (zerop last)
        0.25
        (max 0 (- 1 (/ (- (get-internal-real-time) last)
                       internal-time-units-per-second))))))

(-> minimap-page-scrolling-p (buffer) boolean)
(defun minimap-page-scrolling-p (page)
  "Whether PAGE's scroll listener has seen a scroll that has not settled."
  (handler-case
      (let ((value (ffi-buffer-evaluate-javascript
                    page
                    "(function(){var p=window.nyxtMinimapPage;return (p&&p.scrolling)?1:0;})()")))
        (and (numberp value) (= value 1)))
    (error ()
      nil)))

(-> minimap-request-repaint (minimap-panel) t)
(defun minimap-request-repaint (panel)
  "Paint PANEL's page again once it is still.
A paint that is already running, and further requests in the following
second, collapse into one follow-up. The first paint waits a quarter-second
so the page can settle. Later paints wait out a scroll gesture."
  (let (begin)
    (sera:synchronized (panel)
      (unless (or (closed-p panel) (dead-buffer-p panel))
        (setf (repaint-requested-p panel) t)
        (unless (painting-p panel)
          (setf (painting-p panel) t
                begin t))))
    (when begin
      (run-thread "minimap-repaint"
        (minimap-repaint-loop panel))))
  nil)

(-> minimap-repaint-loop (minimap-panel) t)
(defun minimap-repaint-loop (panel)
  "Paint collapsed document requests until none remain."
  (loop
    (let (wait page)
      (sera:synchronized (panel)
        (unless (and (repaint-requested-p panel)
                     (not (closed-p panel))
                     (not (dead-buffer-p panel))
                     (minimap-mappable-p (mapped-page panel)))
          (setf (painting-p panel) nil)
          (return))
        (setf wait (minimap-repaint-delay panel)
              page (mapped-page panel)
              (repaint-requested-p panel) nil))
      (when (plusp wait)
        (sleep wait))
      (cond
        ((not (and (eq page (mapped-page panel))
                   (minimap-mappable-p page)
                   (not (closed-p panel))
                   (not (dead-buffer-p panel))))
         nil)
        ((and (plusp (last-paint-time panel))
              (minimap-page-scrolling-p page))
         (sera:synchronized (panel)
           (setf (repaint-requested-p panel) t))
         (sleep 0.5))
        (t
         (unwind-protect
              (handler-case (update-document-snapshot page)
                (error (condition)
                  (log:debug "Minimap repaint failed: ~a" condition)))
           (sera:synchronized (panel)
             (setf (last-paint-time panel) (get-internal-real-time))))))))
  nil)

(-> minimap-pull (minimap-panel boolean) t)
(defun minimap-pull (panel scroll-p)
  "Read the mapped page and move PANEL's mark. Scroll the page when SCROLL-P is set."
  (let ((page (mapped-page panel)))
    (when (minimap-mappable-p page)
      (let* ((target (and scroll-p (minimap-read-target panel)))
             (metrics (if target
                          (minimap-read-metrics page (first target) (second target) t)
                          (minimap-read-metrics page 0 0 nil))))
        (when metrics
          (minimap-show-viewport panel metrics)))))
  nil)

(-> minimap-page-script (string string) string)
(defun minimap-page-script (refresh-url repaint-url)
  "Return the page script that reports scrolling to REFRESH-URL.
Scrolling moves the mark and does not paint. When the page is still and an
image has loaded or the document size has changed, the script asks
REPAINT-URL for a new picture."
  (concatenate
   'string
   "(function(){if(window.nyxtMinimapPage&&window.nyxtMinimapPage.stop)window.nyxtMinimapPage.stop();var refreshURL="
   (cl-json:encode-json-to-string refresh-url)
   ";var repaintURL="
   (cl-json:encode-json-to-string repaint-url)
   ";var sending=false,want=false,scheduled=false,last=-1,scrolling=false,scrollTimer=0,dirty=false,quietTimer=0,seen=false,lastH=0,lastW=0,lastN=-1;function send(){want=true;if(sending)return;sending=true;want=false;fetch(refreshURL,{mode:\"no-cors\"}).then(done,done);function done(){sending=false;if(want)send();}}function fingerprint(){var el=document.scrollingElement||document.documentElement;var imgs=document.images,n=0,i;for(i=0;i<imgs.length;i++)if(imgs[i].complete&&imgs[i].naturalWidth)n++;return[(el&&el.scrollHeight)||1,(el&&el.scrollWidth)||1,n];}function settle(){if(scrolling||!dirty)return;dirty=false;var fp=fingerprint();if(seen&&fp[0]===lastH&&fp[1]===lastW&&fp[2]===lastN)return;seen=true;lastH=fp[0];lastW=fp[1];lastN=fp[2];fetch(repaintURL,{mode:\"no-cors\"});}function arm(reset){if(quietTimer){if(!reset)return;clearTimeout(quietTimer);quietTimer=0;}quietTimer=setTimeout(function(){quietTimer=0;if(scrolling){arm(false);return;}settle();},500);}function poke(reset){dirty=true;arm(reset);}function onScroll(){scrolling=true;if(scrollTimer)clearTimeout(scrollTimer);scrollTimer=setTimeout(function(){scrolling=false;scrollTimer=0;dirty=true;if(quietTimer){clearTimeout(quietTimer);quietTimer=0;}settle();},500);if(scheduled)return;scheduled=true;requestAnimationFrame(function(){scheduled=false;var el=document.scrollingElement||document.documentElement;var h=(el&&el.scrollHeight)||1;var bucket=Math.round((window.scrollY||0)/h*400);if(bucket===last)return;last=bucket;send();});}function onLoad(event){var t=event.target;if(t&&t.localName===\"img\")poke(true);}window.addEventListener(\"scroll\",onScroll,{capture:true,passive:true});window.addEventListener(\"load\",onLoad,true);var observer=null;if(window.MutationObserver&&document.documentElement){observer=new MutationObserver(function(){poke(false);});observer.observe(document.documentElement,{childList:true,subtree:true});}window.nyxtMinimapPage={stop:function(){window.removeEventListener(\"scroll\",onScroll,true);window.removeEventListener(\"load\",onLoad,true);if(scrollTimer)clearTimeout(scrollTimer);if(quietTimer)clearTimeout(quietTimer);if(observer)observer.disconnect();},get scrolling(){return scrolling;}};poke(true);})();"))

(export-always 'note-page-scroll)
(-> note-page-scroll (buffer) t)
(defun note-page-scroll (page)
  "Move the mark of every open minimap that follows PAGE."
  (when (minimap-mappable-p page)
    (dolist (window (window-list))
      (dolist (panel (panel-buffers window))
        (when (and (minimap-panel-p panel)
                   (eq (mapped-page panel) page)
                   (not (closed-p panel))
                   (not (dead-buffer-p panel)))
          (minimap-kick panel)))))
  nil)

(export-always 'note-page-settled)
(-> note-page-settled (buffer) t)
(defun note-page-settled (page)
  "Paint again for every open minimap that follows PAGE."
  (when (minimap-mappable-p page)
    (dolist (window (window-list))
      (dolist (panel (panel-buffers window))
        (when (and (minimap-panel-p panel)
                   (eq (mapped-page panel) page)
                   (not (closed-p panel))
                   (not (dead-buffer-p panel)))
          (minimap-request-repaint panel)))))
  nil)

(-> minimap-install-scroll (minimap-panel buffer) t)
(defun minimap-install-scroll (panel page)
  "Report PAGE's scroll position to PANEL, and ask for a new picture when images load.
CEF reports that from its own scroll listener. Other renderers install a page script."
  (unless (member :nyxt-cef *features*)
    (ffi-buffer-evaluate-javascript-async
     page
     (minimap-page-script
      (minimap-url panel "minimap-refresh" "minimap-refresh"
                   (lambda () (minimap-kick panel)))
      (minimap-url panel "minimap-repaint" "minimap-repaint"
                   (lambda () (minimap-request-repaint panel))))))
  nil)

(-> minimap-stop-scroll ((maybe buffer)) t)
(defun minimap-stop-scroll (page)
  "Remove the scroll reporter from PAGE.
PAGE may be NIL when the panel is not following a page. CEF's listener stays."
  (when (and (minimap-mappable-p page) (not (member :nyxt-cef *features*)))
    (ffi-buffer-evaluate-javascript-async
     page
     "(function(){if(window.nyxtMinimapPage&&window.nyxtMinimapPage.stop)window.nyxtMinimapPage.stop();})()"))
  nil)

(-> minimap-detach-page (minimap-panel) t)
(defun minimap-detach-page (panel)
  "Stop following PANEL's mapped page."
  (let ((page (mapped-page panel)))
    (when (and page (load-handler panel))
      (hooks:remove-hook (buffer-loaded-hook page) (load-handler panel)))
    (setf (load-handler panel) nil
          (mapped-page panel) nil)
    (minimap-stop-scroll page))
  nil)

(-> minimap-attach (minimap-panel buffer) t)
(defun minimap-attach (panel page)
  "Follow PAGE from PANEL."
  (when (minimap-mappable-p page)
    (setf (mapped-page panel) page
          (load-handler panel)
          (make-instance 'hooks:handler
                         :name (gensym "MINIMAP-LOAD")
                         :fn (lambda (buffer)
                               (declare (ignore buffer))
                               (unless (or (closed-p panel) (dead-buffer-p panel))
                                 (minimap-install-scroll panel page)
                                 (minimap-show-image panel)
                                 (minimap-kick panel)))))
    (hooks:add-hook (buffer-loaded-hook page) (load-handler panel))
    (minimap-install-scroll panel page)
    (minimap-show-image panel)
    (minimap-kick panel))
  nil)

(-> minimap-remove-switch (minimap-panel) t)
(defun minimap-remove-switch (panel)
  "Stop noticing which page PANEL's window shows."
  (when (and (switch-handler panel) (window panel))
    (hooks:remove-hook (window-set-buffer-hook (window panel))
                       (switch-handler panel)))
  (setf (switch-handler panel) nil)
  nil)

(-> minimap-ensure-switch (minimap-panel) t)
(defun minimap-ensure-switch (panel)
  "Follow the page PANEL's window shows."
  (when (and (window panel) (not (switch-handler panel)))
    (setf (switch-handler panel)
          (make-instance 'hooks:handler
                         :name (gensym "MINIMAP-SWITCH")
                         :fn (lambda (window buffer)
                               (declare (ignore window))
                               (when (and (not (closed-p panel))
                                          (minimap-mappable-p buffer)
                                          (not (eq buffer (mapped-page panel))))
                                 (minimap-detach-page panel)
                                 (minimap-attach panel buffer)))))
    (hooks:add-hook (window-set-buffer-hook (window panel))
                    (switch-handler panel)))
  nil)

(defmethod (setf document-snapshot) :after (value (buffer web-buffer))
  "A new document picture replaces the one in an open minimap of BUFFER."
  (when (and *browser* (vectorp value) (plusp (length value)))
    (dolist (window (window-list))
      (dolist (panel (panel-buffers window))
        (when (and (minimap-panel-p panel)
                   (eq (mapped-page panel) buffer)
                   (not (closed-p panel))
                   (not (dead-buffer-p panel)))
          (minimap-send-image panel value)
          (minimap-kick panel))))))

(defmethod ffi-buffer-delete :before ((panel minimap-panel))
  "Stop following the page before the panel view is destroyed."
  (setf (closed-p panel) t)
  (minimap-detach-page panel)
  (minimap-remove-switch panel))

(-> minimap-panel-script (string string string) string)
(defun minimap-panel-script (scroll-url ready-url accent)
  "Return the panel script. SCROLL-URL moves the page. READY-URL asks for the picture."
  (concatenate
   'string
   "(function(){var SCROLL=" (cl-json:encode-json-to-string scroll-url)
   ";var READY=" (cl-json:encode-json-to-string ready-url)
   ";var ACCENT=" (cl-json:encode-json-to-string accent)
   ";var frame=null,image=null,box=null,drag=false,grab=0.5,scrollH=1,clientH=1,scrollW=1,scrollX=0,topF=0,heightF=1,leftF=0,widthF=1,sending=false,want=false;function place(){if(!frame||!image||!image.clientHeight||!box)return;var ih=image.clientHeight,iw=image.clientWidth;var h=Math.max(8,heightF*ih),w=Math.max(4,widthF*iw);var t=topF*ih,l=leftF*iw;if(t+h>ih)t=Math.max(0,ih-h);if(l+w>iw)l=Math.max(0,iw-w);box.style.transform=\"translate(\"+l+\"px,\"+t+\"px)\";box.style.width=w+\"px\";box.style.height=h+\"px\";box.style.display=image.getAttribute(\"src\")?\"block\":\"none\";if(drag)return;var host=document.getElementById(\"minimap\");if(!host||!(host.clientHeight>0))return;var view=host.clientHeight,pad=8,scroll=host.scrollTop;if(h>=view)host.scrollTop=Math.max(0,t-pad);else if(t-pad<scroll)host.scrollTop=Math.max(0,t-pad);else if(t+h+pad>scroll+view)host.scrollTop=t+h+pad-view;}function fit(){var host=document.getElementById(\"minimap\");if(!host||!image||!image.naturalWidth||!image.naturalHeight)return;var width=host.clientWidth;if(!(width>0))return;image.style.width=width+\"px\";image.style.height=(image.naturalHeight*width/image.naturalWidth)+\"px\";place();}function sendScroll(){want=true;if(sending)return;sending=true;want=false;fetch(SCROLL,{mode:\"no-cors\"}).then(done,done);function done(){sending=false;if(want)sendScroll();}}function scrollFrom(event){var rect=frame.getBoundingClientRect();if(!rect.height)return;var y=Math.max(0,Math.min(1,(event.clientY-rect.top)/rect.height));var next=y*scrollH-grab*clientH;var maxY=Math.max(0,scrollH-clientH);if(next<0)next=0;if(next>maxY)next=maxY;topF=scrollH?next/scrollH:0;place();window.nyxtMinimap.target=[scrollX,next];sendScroll();}function init(){if(window.nyxtMinimap)return;frame=document.getElementById(\"minimap-frame\");image=document.getElementById(\"minimap-image\");box=document.getElementById(\"minimap-viewport\");if(!frame||!image||!box)return;box.style.backgroundColor=\"color-mix(in srgb, \"+ACCENT+\" 28%, transparent)\";box.style.boxShadow=\"inset 0 0 0 1px \"+ACCENT;image.addEventListener(\"load\",fit);if(window.ResizeObserver){var observer=new ResizeObserver(fit);var host=document.getElementById(\"minimap\");if(host)observer.observe(host);}image.draggable=false;image.addEventListener(\"dragstart\",function(event){event.preventDefault();});frame.addEventListener(\"dragstart\",function(event){event.preventDefault();});frame.addEventListener(\"pointerdown\",function(event){event.preventDefault();var rect=frame.getBoundingClientRect();var local=event.clientY-rect.top;var boxTop=topF*rect.height;var boxH=Math.max(8,heightF*rect.height);grab=(local>=boxTop&&local<=boxTop+boxH&&boxH>0)?(local-boxTop)/boxH:0.5;drag=true;if(frame.setPointerCapture)frame.setPointerCapture(event.pointerId);scrollFrom(event);});frame.addEventListener(\"pointermove\",function(event){if(drag)scrollFrom(event);});function end(){drag=false;}frame.addEventListener(\"pointerup\",end);frame.addEventListener(\"pointercancel\",end);window.nyxtMinimap={showImage:function(url){if(image.getAttribute(\"src\")!==url)image.src=url;},showViewport:function(top,height,left,width,sh,ch,sw){scrollH=sh;clientH=ch;scrollW=sw;scrollX=left*sw;if(!drag){topF=top;heightF=height;leftF=left;widthF=width;place();}},target:null};}function boot(tries){if(!document.getElementById(\"minimap-frame\")&&tries<120){requestAnimationFrame(function(){boot(tries+1);});return;}init();if(READY)fetch(READY,{mode:\"no-cors\"});}boot(0);})();"))

(-> minimap-install-ui (minimap-panel) t)
(defun minimap-install-ui (panel)
  "Start PANEL's script and follow the mapped page.
The page markup is inserted as HTML, which does not run a script element, so
the script is evaluated on its own. Loading the panel clears its `lisp'
callbacks, so this also puts the scroll reporter back."
  (unless (or (closed-p panel) (dead-buffer-p panel))
    (let* ((accent (or (and *browser*
                            (theme *browser*)
                            (theme:action-color (theme *browser*)))
                       "#37A8E4"))
           (scroll-url (minimap-url panel "minimap-scroll" "minimap-scroll"
                                    (lambda () (minimap-kick panel :scroll t))))
           (ready-url (minimap-url panel "minimap-ready" "minimap-ready"
                                   (lambda ()
                                     (minimap-show-image panel)
                                     (minimap-kick panel))))
           (page (mapped-page panel)))
      (ffi-buffer-evaluate-javascript-async
       panel
       (minimap-panel-script scroll-url ready-url accent))
      (when (minimap-mappable-p page)
        (minimap-install-scroll panel page))))
  nil)

(defmethod on-signal-load-finished :after ((panel minimap-panel) url title)
  "Install the minimap script once the panel document is in place."
  (declare (ignore url title))
  (minimap-install-ui panel))

(-> minimap-showing-p (minimap-panel) boolean)
(defun minimap-showing-p (panel)
  "Whether PANEL is already showing the minimap page."
  (eq 'minimap (ignore-errors (internal-page-name (url panel)))))

(defmethod panel-header-html ((panel minimap-panel))
  "The glyph in assets/glyphs/minimap.svg. The word does not fit the default panel width."
  (declare (ignore panel))
  (or (gethash "minimap.svg" *static-data*)
      (setf (gethash "minimap.svg" *static-data*)
            (alex:read-file-into-string
             (asdf:system-relative-pathname :nyxt "assets/glyphs/minimap.svg")))))

(define-internal-page minimap ()
    (:title "Minimap")
  "Show the page beside this panel and mark the region on screen."
  (spinneret:with-html-string
    (:nstyle
      '("#nyxt-panel-content:has(#minimap)"
        :overflow "hidden")
      '("#minimap"
        :position "absolute"
        :top "36px"
        :right "0"
        :bottom "0"
        :left "0"
        :overflow-x "hidden"
        :overflow-y "auto"
        :user-select "none")
      '("#minimap-frame"
        :position "relative"
        :width "100%"
        :cursor "pointer"
        :touch-action "none"
        :-webkit-user-drag "none")
      '("#minimap-image"
        :display "block"
        :width "100%"
        :height "auto"
        :pointer-events "none"
        :-webkit-user-drag "none")
      '("#minimap-viewport"
        :position "absolute"
        :top "0"
        :left "0"
        :display "none"
        :box-sizing "border-box"
        :overflow "hidden"
        :border-radius "2px"
        :pointer-events "none"))
    (:div :id "minimap"
          (:div :id "minimap-frame"
                (:img :id "minimap-image" :alt "" :draggable "false")
                (:div :id "minimap-viewport")))))

(define-command-global add-minimap-panel ((window window))
  "Add a panel that shows a minimap of the page on the left of WINDOW."
  (let ((panel (or (find-if #'minimap-panel-p (panel-buffers window))
                   (add-panel-buffer window
                                     (make-instance 'minimap-panel
                                                    :side :left
                                                    :title "Minimap"
                                                    :width 200)))))
    (setf (closed-p panel) nil)
    (unless (minimap-showing-p panel)
      (ffi-buffer-load panel (quri:uri (nyxt-url 'minimap))))
    (minimap-ensure-switch panel)
    (let ((page (and (window panel) (buffer (window panel)))))
      (when (minimap-mappable-p page)
        (minimap-detach-page panel)
        (minimap-attach panel page)))
    (when (minimap-showing-p panel)
      (minimap-install-ui panel))
    panel))
