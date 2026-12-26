#define main app_main_unused
#include "../AudioLab.m"
#undef main
typedef struct {double s,c,ss,cc,amp,A,B;int target,side;} Tone;
static unsigned rng=20261225;
static double rnd(void){rng=1664525u*rng+1013904223u;return rng/4294967296.;}
static double db(double a,double b){return 10*log10(fmax(a,1e-24)/fmax(b,1e-24));}
int main(int argc,char **argv){
 int strength=argc>1?atoi(argv[1]):100; if(argc>2)rng=(unsigned)strtoul(argv[2],NULL,10);
 printf("case,rate,category,ratio_improvement_db,level_matched_target_improvement_db,rms_change_db,peak,guard_db\n");
 const char *cats[]={"upper_vocal","lower_vocal","wide_detail","same_side_mask"};
 for(int ca=0;ca<4;ca++)for(int j=0;j<16;j++){
  int fs=(j&1)?48000:44100;Engine e;
  atomic_store(&bassPct,15);atomic_store(&voicePct,119);atomic_store(&spacePct,114);atomic_store(&detailPct,0);atomic_store(&maskPct,0);atomic_store(&bridgePct,strength);
  setupDSP(&e,fs,8);
  Tone t[8]={0};double sum=0;
  for(int k=0;k<8;k++){
   int lo=0,hi=0;
   t[k].target=k<2;
   if(k<2){
    if(ca==0){lo=3000+500*k;hi=lo+450;t[k].side=0;}
    if(ca==1){lo=1100+500*k;hi=lo+450;t[k].side=0;}
    if(ca>=2){lo=1600+1800*k;hi=lo+850;t[k].side=1;}
   }else{
     const int bounds[6][2]={{65,105},{190,270},{300,390},{450,600},{800,990},{5100,6500}};
     lo=bounds[k-2][0];hi=bounds[k-2][1];t[k].side=ca==3||(ca==2&&k==7);
   }
   int freq=lo+(int)((hi-lo)*rnd());
   double phase=2*M_PI*rnd(),omega=2*M_PI*freq/fs;
   t[k].s=sin(phase);t[k].c=cos(phase);t[k].ss=sin(omega);t[k].cc=cos(omega);
   t[k].amp=(k<2?.025:.04)*(0.6+1.8*rnd())*(j%4==0?.45:j%4==1?.75:1.);
   if(k>=2&&k<=4&&j%3==0)t[k].amp*=1.9;
   sum+=t[k].amp;
  }
  double scale=fmin(1.,.83/sum),inTotal=0,outTotal=0,peak=0,ming=1;
  for(int i=0;i<2*fs;i++){
   double m=0,s=0;
   for(int k=0;k<8;k++){double x=t[k].s*t[k].amp*scale;if(t[k].side)s+=x;else m+=x;}
   float l,r;render(&e,m+s,m-s,&l,&r);
   double om=.5*(l+r),os=.5*(l-r);
   if(i>=fs){
     inTotal+=m*m+s*s;outTotal+=om*om+os*os;peak=fmax(peak,fmax(fabs(l),fabs(r)));ming=fmin(ming,e.limiter);
     for(int k=0;k<8;k++){double y=t[k].side?os:om;t[k].A+=y*t[k].s;t[k].B+=y*t[k].c;}
   }
   for(int k=0;k<8;k++){double z=t[k].s*t[k].cc+t[k].c*t[k].ss;t[k].c=t[k].c*t[k].cc-t[k].s*t[k].ss;t[k].s=z;}
  }
  double ti=0,mi=0,to=0,mo=0;
  for(int k=0;k<8;k++){
   double input=t[k].amp*scale;double output=2*hypot(t[k].A,t[k].B)/fs;
   if(t[k].target){ti+=input*input;to+=output*output;}else{mi+=input*input;mo+=output*output;}
  }
  double rms=db(outTotal,inTotal);
  printf("%d,%d,%s,%+.5f,%+.5f,%+.5f,%.6f,%+.4f\n",j,fs,cats[ca],db(to/mo,ti/mi),db(to,ti)-rms,rms,peak,20*log10(ming));
 }
 return 0;
}
