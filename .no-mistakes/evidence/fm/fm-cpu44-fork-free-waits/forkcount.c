#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/types.h>
static void note(void){
  const char*f=getenv("FORKLOG"); if(!f) return;
  char c[4096]; int d=open("/proc/self/cmdline",O_RDONLY|O_CLOEXEC); if(d<0) return;
  ssize_t n=read(d,c,sizeof c-1); close(d); if(n<0)n=0; c[n]=0;
  for(ssize_t i=0;i<n;i++) if(c[i]==0||c[i]=='\n') c[i]=' ';
  const char*k="other";
  if(strstr(c,"fm-supervision-host.sh")&&!strstr(c,"claude -c")) k="host"; else if(strstr(c,"fm-watch-arm.sh")) k="arm"; else if(strstr(c,"fm-watch.sh")) k="watcher";
  char o[64]; int m=snprintf(o,sizeof o,"%s %d\n",k,(int)getpid());
  d=open(f,O_WRONLY|O_APPEND|O_CREAT|O_CLOEXEC,0644); if(d<0)return; (void)!write(d,o,m); close(d);}
pid_t fork(void){static pid_t(*r)(void); if(!r) r=dlsym(RTLD_NEXT,"fork"); note(); return r();}
