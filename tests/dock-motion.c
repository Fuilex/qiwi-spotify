// Standalone regression test. Run with cc -std=c11 tests/dock-motion.c -lm.
#include "../tweak/Sources/Redesigned/Navbar/DockMotion.h"
#undef NDEBUG
#include <assert.h>
#include <stdio.h>

static SGRDockPose rest(bool compact) {
    double x = compact ? 1 : 0;
    return (SGRDockPose){x,x,x};
}

static void same(SGRDockPose a, SGRDockPose b) {
    assert(a.tabs == b.tabs && a.squeeze == b.squeeze && a.drop == b.drop);
}

static void checkOutline(double width, double height, double t) {
    double edge = SGRDockInset(width,48) * fmax(0,fmin(1,t));
    double span = width - 2*edge;
    double inset = 24 + (width/8 - 24)*(1-fmax(0,fmin(1,t)));
    SGRDockOutline o = SGRDockOutlineAt(span,height,48,t,inset);
    assert(o.radius >= 22 && o.radius <= 36);
    assert(o.leftWidth >= 2*o.radius && o.leftWidth <= span);
    assert(o.rightWidth >= 2*o.radius && o.rightWidth <= span);
    if (t >= 1) assert(o.leftWidth == 48 && o.rightWidth == 48);
    if (t <= 0) assert(o.leftWidth == width && o.radius == height/2);
}

static void run(int hz, bool compact) {
    SGRDockPose a = rest(!compact), v = {0}, last = a;
    double dt = 1.0 / hz, duration = SGRDockDuration(a,compact);
    int count = (int)ceil(duration*hz);
    for (int i=1; i<=count; ++i) {
        SGRDockPose p = SGRDockSample(a,v,compact,i*dt/duration);
        assert(fabs(p.tabs-last.tabs) < 12*dt);
        SGRDockPose velocity = {(p.tabs-last.tabs)/dt, (p.squeeze-last.squeeze)/dt, (p.drop-last.drop)/dt};
        same(SGRDockSample(p, velocity, !compact, 0),p);
        same(SGRDockSample(p, velocity, !compact, 1),a);
        double back=SGRDockDuration(p,!compact);
        SGRDockPose prev=p;
        for (int k=0;k<=ceil(back*hz);++k) {
            SGRDockPose q=SGRDockSample(p,velocity,!compact,back>0?k*dt/back:1);
            assert(fabs(q.tabs-prev.tabs) < 16*dt);
            assert(fabs(q.squeeze-prev.squeeze) < 12*dt);
            assert(fabs(q.drop-prev.drop) < 14*dt);
            assert(q.squeeze>=-0.045 && q.squeeze<=1.045);
            assert(q.drop>=-0.04 && q.drop<=1.04);
            for (int width=280;width<=440;width+=40)
                for(int h=44;h<=72;h+=4)checkOutline(width,h,q.tabs);
            prev=q;
        }
        last=p;
    }
    same(last,rest(compact));
}

int main(void) {
    for (int hz=60;hz<=120;hz+=10) {
        run(hz,false);
        run(hz,true);
    }
    SGRDockPose v={0};
    SGRDockPose open=SGRDockSample(rest(true),v,false,0.090/kSGRDockFullDuration);
    assert(open.tabs < 0.30 && open.squeeze > 0.70 && open.drop < 0.45);
    SGRDockPose closed=SGRDockSample(rest(false),v,true,0.058/kSGRDockFullDuration);
    assert(closed.tabs > 0 && closed.squeeze > 0 && closed.drop == 0);
    assert(SGRDockFrameStep(0.06,1./120) < 0.012);
    assert(SGRDockFrameStep(0.3,1./120) == 0.3);
    puts("Dock motion: both directions, 60-120 Hz, reversals, geometry and stalls passed");
}
