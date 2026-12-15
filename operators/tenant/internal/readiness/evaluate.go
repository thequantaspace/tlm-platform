/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package readiness

import (
	"fmt"
	"strings"

	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

// Reasons of a <Blueprint>ServiceReady condition that come from the child CR.
const (
	ReasonServiceReady       = "ServiceReady"
	ReasonIrreconcilable     = "Irreconcilable"
	ReasonConditionNotTrue   = "ConditionNotTrue"
	ReasonManifestUnreadable = "ManifestUnreadable"
	ReasonWorkloadsNotReady  = "WorkloadsNotReady"
)

const (
	conditionIrreconcilable = "Irreconcilable"
	conditionReady          = "Ready"
	kindStatefulSet         = "StatefulSet"
)

// Workload is a Deployment or StatefulSet of the release, as read from the cache.
type Workload struct {
	Ref                            ObjectRef
	Found                          bool
	Generation, ObservedGeneration int64
	// Desired is spec.replicas (nil counts as 1); the others are status.replicas, readyReplicas and updatedReplicas.
	Desired, Replicas, Ready, Updated int32
	// CurrentRevision and UpdateRevision are set for a StatefulSet only.
	CurrentRevision, UpdateRevision string
	// ProgressingStatus and ProgressingReason are the Deployment's Progressing condition, if any.
	ProgressingStatus metav1.ConditionStatus
	ProgressingReason string
}

// ConditionObject is an object of the release whose kind is in the configured readinessKinds.
type ConditionObject struct {
	Ref   ObjectRef
	Found bool
	// Ready is nil while the object has no Ready condition.
	Ready *metav1.Condition
}

// Input is everything Evaluate looks at for one child CR.
type Input struct {
	Child              *unstructured.Unstructured
	ReadinessCondition string
	Workloads          []Workload
	ConditionObjects   []ConditionObject
}

// Result is the readiness of one child CR.
type Result struct {
	Ready           bool
	Reason, Message string
	// ReadyReplicas and DesiredReplicas are sums over the Workloads.
	ReadyReplicas, DesiredReplicas int32
	// InProgress says a not-ready result is a rollout that is still moving: the child or its first
	// release doesn't exist yet, or every failing workload is mid-rollout by its own status.
	InProgress bool
}

// WorkloadRolledOut reports whether w exists and runs its desired replicas, all ready and updated,
// for its current generation, with no surplus pod left.
func WorkloadRolledOut(w Workload) bool {
	if !w.Found || w.ObservedGeneration < w.Generation {
		return false
	}
	if w.Ready != w.Desired || w.Updated != w.Desired || w.Replicas != w.Desired {
		return false
	}
	if w.Ref.Kind == kindStatefulSet && w.CurrentRevision != "" && w.UpdateRevision != "" {
		return w.CurrentRevision == w.UpdateRevision
	}
	return true
}

// reasonNewReplicaSetAvailable is the Progressing reason of a Deployment whose rollout completed.
const reasonNewReplicaSetAvailable = "NewReplicaSetAvailable"

// WorkloadInProgress reports whether a workload that isn't rolled out is still rolling out, by the
// status its own controller persisted. A Deployment past its progress deadline is not in progress,
// and neither is a completed rollout that lost a pod.
func WorkloadInProgress(w Workload) bool {
	if !w.Found || w.ObservedGeneration < w.Generation {
		return true
	}
	if w.Ref.Kind == kindStatefulSet {
		return w.CurrentRevision != "" && w.UpdateRevision != "" && w.CurrentRevision != w.UpdateRevision
	}
	return w.ProgressingStatus == metav1.ConditionTrue && w.ProgressingReason != reasonNewReplicaSetAvailable
}

// Evaluate applies the decision 34 rules in order; the first that fails gives the reason.
func Evaluate(in Input) Result {
	res := Result{}
	for _, w := range in.Workloads {
		res.ReadyReplicas += w.Ready
		res.DesiredReplicas += w.Desired
	}
	if in.Child == nil {
		res.Reason, res.Message, res.InProgress = ReasonConditionNotTrue, "child CR does not exist", true
		return res
	}
	prefix := in.Child.GetKind() + " " + in.Child.GetName() + ": "
	conds := childConditions(in.Child)

	if c := meta.FindStatusCondition(conds, conditionIrreconcilable); c != nil && c.Status == metav1.ConditionTrue {
		res.Reason, res.Message = ReasonIrreconcilable, prefix+"Irreconcilable: "+c.Message
		return res
	}
	if msg, ok, waiting := readinessConditionTrue(in.Child, conds, in.ReadinessCondition); !ok {
		res.Reason, res.Message, res.InProgress = ReasonConditionNotTrue, prefix+msg, waiting
		return res
	}
	if manifest, _, _ := unstructured.NestedString(in.Child.Object, "status", "deployedRelease", "manifest"); manifest != "" {
		if _, err := ReleaseObjects(manifest, in.Child.GetNamespace()); err != nil {
			res.Reason, res.Message = ReasonManifestUnreadable, prefix+"cannot parse status.deployedRelease.manifest: "+err.Error()
			return res
		}
	}
	if waiting, moving := notRolledOut(in); len(waiting) > 0 {
		res.Reason, res.Message, res.InProgress = ReasonWorkloadsNotReady, prefix+strings.Join(waiting, "; "), moving
		return res
	}
	res.Ready = true
	res.Reason = ReasonServiceReady
	res.Message = fmt.Sprintf("%s%s is True; %d workloads rolled out (%d/%d replicas)",
		prefix, in.ReadinessCondition, len(in.Workloads)+len(in.ConditionObjects), res.ReadyReplicas, res.DesiredReplicas)
	return res
}

// readinessConditionTrue returns the message when the condition isn't True, and whether that is a
// wait: no condition or no release yet, or a condition for an older generation.
func readinessConditionTrue(child *unstructured.Unstructured, conds []metav1.Condition, name string) (msg string, ok, waiting bool) {
	c := meta.FindStatusCondition(conds, name)
	if c == nil {
		return name + " is missing", false, true
	}
	if c.Status != metav1.ConditionTrue {
		msg := fmt.Sprintf("%s is %s", name, c.Status)
		if c.Reason != "" || c.Message != "" {
			msg += fmt.Sprintf(" (%s: %s)", c.Reason, c.Message)
		}
		_, released, _ := unstructured.NestedMap(child.Object, "status", "deployedRelease")
		return msg, false, !released
	}
	if og, found, _ := unstructured.NestedInt64(child.Object, "status", "observedGeneration"); found && og < child.GetGeneration() {
		return fmt.Sprintf("%s condition is for generation %d, not %d", name, og, child.GetGeneration()), false, true
	}
	return "", true, false
}

// notRolledOut describes every workload and object that isn't ready, and reports whether all of
// them are still rolling out.
func notRolledOut(in Input) (out []string, inProgress bool) {
	inProgress = true
	for _, w := range in.Workloads {
		id := strings.ToLower(w.Ref.Kind) + "/" + w.Ref.Name
		switch {
		case !w.Found:
			out = append(out, id+" not found")
		case !WorkloadRolledOut(w):
			inProgress = inProgress && WorkloadInProgress(w)
			msg := fmt.Sprintf("%s %d/%d ready, %d/%d updated", id, w.Ready, w.Desired, w.Updated, w.Desired)
			if w.Replicas != w.Desired {
				msg += fmt.Sprintf(", %d replicas", w.Replicas)
			}
			if w.ObservedGeneration < w.Generation {
				msg += fmt.Sprintf(", generation %d not observed", w.Generation)
			}
			if w.Ref.Kind == kindStatefulSet && w.CurrentRevision != "" && w.UpdateRevision != "" && w.CurrentRevision != w.UpdateRevision {
				msg += ", revision update in progress"
			}
			out = append(out, msg)
		}
	}
	for _, o := range in.ConditionObjects {
		id := objectID(o.Ref)
		if !o.Found || o.Ready == nil || o.Ready.Status != metav1.ConditionTrue {
			// A readinessKinds object has no generic progress signal; a new one counts as moving.
			inProgress = inProgress && (!o.Found || o.Ready == nil)
		}
		switch {
		case !o.Found:
			out = append(out, id+" not found")
		case o.Ready == nil:
			out = append(out, id+" has no Ready condition")
		case o.Ready.Status != metav1.ConditionTrue:
			out = append(out, fmt.Sprintf("%s Ready=%s (%s)", id, o.Ready.Status, o.Ready.Reason))
		}
	}
	return out, inProgress
}

// objectID is <kind>.<group>/<name>, as kubectl names it.
func objectID(r ObjectRef) string {
	gv, _ := schema.ParseGroupVersion(r.APIVersion)
	kind := strings.ToLower(r.Kind)
	if gv.Group != "" {
		kind += "." + gv.Group
	}
	return kind + "/" + r.Name
}

// childConditions reads status.conditions leniently: Helm operator conditions carry no observedGeneration.
func childConditions(u *unstructured.Unstructured) []metav1.Condition {
	raw, _, _ := unstructured.NestedSlice(u.Object, "status", "conditions")
	return ParseConditions(raw)
}

// ParseConditions converts an unstructured conditions list, skipping entries without a type.
func ParseConditions(raw []any) []metav1.Condition {
	out := make([]metav1.Condition, 0, len(raw))
	for _, item := range raw {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		c := metav1.Condition{}
		c.Type, _ = m["type"].(string)
		if c.Type == "" {
			continue
		}
		status, _ := m["status"].(string)
		c.Status = metav1.ConditionStatus(status)
		c.Reason, _ = m["reason"].(string)
		c.Message, _ = m["message"].(string)
		if og, ok := m["observedGeneration"].(int64); ok {
			c.ObservedGeneration = og
		}
		out = append(out, c)
	}
	return out
}

// ReadyCondition returns the Ready condition of an unstructured object, or nil.
func ReadyCondition(u *unstructured.Unstructured) *metav1.Condition {
	conds := childConditions(u)
	if c := meta.FindStatusCondition(conds, conditionReady); c != nil {
		cp := *c
		return &cp
	}
	return nil
}
