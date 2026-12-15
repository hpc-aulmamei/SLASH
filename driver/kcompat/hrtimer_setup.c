/**
 * Copyright (C) 2026 Advanced Micro Devices, Inc. All rights reserved.
 * This program is free software; you can redistribute it and/or modify it under the terms of the
 * GNU General Public License as published by the Free Software Foundation; version 2.
 *
 * This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without
 * even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU
 * General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License along with this program; if
 * not, write to the Free Software Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA
 * 02110-1301, USA.
 */

/* hrtimer_setup() (6.13) */
#include <linux/module.h>
#include <linux/hrtimer.h>

static enum hrtimer_restart conftest_fn(struct hrtimer *t)
{
    return HRTIMER_NORESTART;
}

static int __init conftest_init(void)
{
    static struct hrtimer t;

    hrtimer_setup(&t, conftest_fn, CLOCK_MONOTONIC, HRTIMER_MODE_REL);
    return 0;
}

static void __exit conftest_exit(void)
{
}

MODULE_LICENSE("GPL");
module_init(conftest_init);
module_exit(conftest_exit);
