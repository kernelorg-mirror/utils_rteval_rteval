# SPDX-License-Identifier: GPL-2.0-or-later
""" Module containing class Stressng to manage stress-ng as an rteval load """
import os
import os.path
import time
import subprocess
import signal
import sys
from rteval.modules.loads import CommandLineLoad
from rteval.Log import Log
from rteval.systopology import SysTopology
from rteval.cpulist_utils import CpuList
from rteval.cpuset import cpuset_preexec


def validate_stressors(stressor_list):
    """Validate multiple stressor names.

    Args:
        stressor_list: stressor names to validate, either as a list
                       (from repeated --stressng-stressor) or a
                       comma-separated string (from --stressng-stressors)

    Returns:
        The list of stripped, validated stressor names.

    If any stressor is invalid, prints an error and exits via sys.exit(1).
    """
    valid = get_valid_stressors()
    if isinstance(stressor_list, str):
        stressor_list = stressor_list.split(",")
    stressors = [word.strip() for word in stressor_list]
    invalid = []
    for stressor in stressors:
        if stressor not in valid:
            invalid.append(stressor)

    if invalid:
        print(f"Invalid stress-ng stressor: '{' '.join(invalid)}'. "
               f"Run 'stress-ng --stressors' to see valid options.")
        sys.exit(1)
    return stressors

def get_valid_stressors():
    """Query stress-ng for list of valid stressor names."""
    try:
        result = subprocess.run(['stress-ng', '--stressors'],
                                capture_output=True, text=True, check=True)
        return result.stdout.strip().split()
    except FileNotFoundError:
        print("stress-ng is not installed. Please install the stress-ng package.")
        sys.exit(1)
    except subprocess.CalledProcessError as e:
        print(f"Failed to query stress-ng stressors: {e}")
        sys.exit(1)

class Stressng(CommandLineLoad):
    " This class creates a load module that runs stress-ng "
    def __init__(self, config, logger):
        CommandLineLoad.__init__(self, "stressng", config, logger)
        self.logger = logger
        self.started = False
        self.process = None
        self.cfg = config
        self.__in = None
        self.__out = None
        self.__err = None
        self.__nullfp = None
        self.args = None
        " Warn if both stressor and stressors are invoked "
        if (self.cfg.stressors is not None and self.cfg.stressor is not None):
            self._log(Log.WARN,"In cases where stressng-stressor and stressng-stressors are both invoked, rteval will choose only stressors")
        " Only run this module if the user specifies an stressor "
        if (self.cfg.stressors is not None):
            requested = self.cfg.stressors
        elif (self.cfg.stressor is not None):
            requested = list(self.cfg.stressor)
        else:
            requested = None

        if requested is None:
            self._donotrun = True
        else:
            self.cfg.stressors = validate_stressors(requested)
            self._donotrun = False

        if self.cfg.workers is not None:
            try:
                 if int(self.cfg.workers) < 0:
                    raise ValueError
            except (ValueError, TypeError):
                self._log(Log.WARN,"Stress-ng workers must be an int >= 0")
                self._donotrun = True

        # When this module runs, other load modules should not
        self.set_exclusive()

    def _WorkloadSetup(self):
        " Since there is nothing to build, we don't need to do anything here "
        return

    def _WorkloadBuild(self):
        " Nothing to build, so we are ready "
        self._setReady()

    def _WorkloadPrepare(self):
        " Set-up logging "
        self.__nullfp = os.open("/dev/null", os.O_RDWR)
        self.__in = self.__nullfp
        if self._logging:
            self.__out = self.open_logfile("stressng.stdout")
            self.__err = self.open_logfile("stressng.stderr")
        else:
            self.__out = self.__err = self.__nullfp

        # stress-ng is only run if the user specifies an stressor
        self.args = ['stress-ng']
        stressors = self.cfg.stressors
        workers = self.cfg.workers
        for stressor in stressors:
            self.args.append(f'--{stressor}')
            if workers is not None:
                self.args.append(workers)
        if self.cfg.timeout is not None:
            self.args.append('--timeout')
            self.args.append(self.cfg.timeout)

        systop = SysTopology()
        # get the number of nodes
        nodes = systop.getnodes()

        # get the cpus for each node
        cpus = {}
        for n in nodes:
            cpus[n] = systop.getcpus(int(n))
            # if a cpulist was specified, only allow cpus in that list on the node
            if self.cpulist:
                cpus[n] = [c for c in cpus[n] if c in CpuList(self.cpulist).cpus]
            # if a cpulist was not specified, exclude isolated cpus
            else:
                cpus[n] = CpuList(cpus[n]).nonisolated().cpus


        # remove nodes with no cpus available for running
        for node, cpu in cpus.items():
            if not cpu:
                nodes.remove(node)
                self._log(Log.DEBUG, f"node {node} has no available cpus, removing")

        # Always apply taskset to restrict stress-ng to available CPUs
        # This ensures isolated CPUs are excluded (reserved for measurement modules)
        all_cpus = []
        for node in nodes:
            all_cpus.extend(cpus[node])

        if all_cpus:
            cpulist = ",".join([str(c) for c in all_cpus])
            self.args.extend(['--taskset', cpulist])

    def _WorkloadTask(self):
        """ Kick of the workload here """
        if self.started:
            # Only start the task once
            return

        self._log(Log.DEBUG, f'starting with {" ".join(self.args)}')
        # When a loads cpuset is in use, self-home into it before exec so
        # stress-ng and its workers are confined to the load CPUs.
        preexec_fn = cpuset_preexec(self._cfg.cpuset_path, strict=True)
        try:
            self.process = subprocess.Popen(self.args,
                                            stdout=self.__out,
                                            stderr=self.__err,
                                            stdin=self.__in,
                                            preexec_fn=preexec_fn)
            self.started = True
            self.jobs = 1
            self._log(Log.DEBUG, "running")
        except OSError:
            self._log(Log.DEBUG, "Failed to run")
            self.started = False
        return

    def WorkloadAlive(self):
        " Return true if stress-ng workload is alive "
        if self.started:
            return self.process.poll() is None
        return False

    def _WorkloadCleanup(self):
        " Makesure to kill stress-ng before rteval ends "
        if not self.started:
            return
        # poll() returns None if the process is still running
        while self.process.poll() is None:
            self._log(Log.DEBUG, "Sending SIGINT")
            self.process.send_signal(signal.SIGINT)
            time.sleep(2)
        return


def create(config, logger):
    """ Create an instance of the Stressng class in stressng module """
    return Stressng(config, logger)

def ModuleParameters():
    """ Commandline options for Stress-ng """
    return {
        "stressor": {
            "descr": "stressor to run; repeat the flag to run several in parallel "
                     "(e.g., --stressng-stressor cpu --stressng-stressor vm)",
            "action": "append",
            "metavar": "NAME"
        },
        "stressors": {
            "descr": "comma-separated stressors to run in parallel (e.g., cpu,vm,io)",
            "metavar": "LIST"
        },
        "workers": {
            "descr": "number of workers(default: 0 = one per CPU)",
            "default": "0",
            "metavar" : "N"
        },
        "timeout": {
            "descr": "timeout after T seconds",
            "metavar" : "T"
        },
        }
