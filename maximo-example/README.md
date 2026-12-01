# IBM Maximo Application Suite — Kasten backup and restore

> **Moved from enterprise-blueprint.** This folder was moved on 2026-12-01 from
> [kastendevhub/enterprise-blueprint](https://github.com/kastendevhub/enterprise-blueprint/tree/09153a9/maximo)
> (the link shows the last commit that contains it, with its history). The blueprints and
> procedures were moved without change. enterprise-blueprint now covers Kasten operations only.

> **This is an example, not a turnkey solution.** It was developed against specific Maximo, MongoCE
> and DB2u deployments. Copy it, adapt it to your own deployment, and validate the backup and the
> restore before you rely on it. See the ownership disclaimer in the [repository README](../README.md).

The concept deck [maximo.pptx](./maximo.pptx) explains the approach before you read the procedures.

# Goal 

Implement the backup and restore worflow as described in [Maximo documentation](https://www.ibm.com/docs/en/masv-and-l/cd?topic=administering-backing-up-restoring-maximo-application-suite).

# Components 

Backup and restore of IBM Maximo consist on backing up several components

- MongoDB for Maximo Application Suite 
- Maximo Application Suite Core 
- Maximo Manage 
- IoT Tool 
- Maximo Visual Inspection
- Maximo Monitor
- Maximo Optimizer
- Maximo Collaborate 
- Maximo Health or Maximo Health and Predict 
- Maximo Predict


# Supported component 

In this example we only support the 3 first components 

- [MongoDB for Maximo Application Suite](./mongoce/)
- [Maximo Application Suite Core](./mascore/)
- [Maximo Manage](./manage/)

But we'll include the rest in the future depending of our customer requests.

# Full DR 

If you need to execute a full DR follow this [documentation](./full-dr/full-dr.md) 
